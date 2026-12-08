import Foundation
import UIKit
import TellCore
import TellMeetings
import TellSync
import XCTest
@testable import Tell

/// Build 22: pairing only after an explicit yes, German strings that really resolve, a probe log that
/// never crashes on a bad disk, truthful deletes and key rotation, and a lossless Mac↔iPhone meeting
/// roundtrip. The Mac side is the real one: `TellDatabase` + `SyncDatabaseBridge` + `TellSyncStore`,
/// talking to this iPhone's `TellSyncController` through an in-memory Tell Relay (`D-022`).
@MainActor
final class Build22HardeningAndSyncE2ETests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-build22-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "tell.build22.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeSync(in dir: URL) throws -> TellSyncController {
        let sync = TellSyncController(directory: dir.appendingPathComponent("sync", isDirectory: true), defaults: try makeDefaults())
        sync.bonjourEnabled = false
        return sync
    }

    private func makeCompanion(in dir: URL, sync: TellSyncController? = nil, summarizer: (() -> TellMeetingSummarizer)? = nil) throws -> TellCompanionStore {
        TellCompanionStore(
            historyStore: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
            meetingStore: TellMeetingStore(directory: dir),
            glossaryStore: TellGlossaryStore(directory: dir),
            snippetStore: TellSnippetStore(directory: dir),
            sync: try sync ?? makeSync(in: dir),
            makeSummarizer: summarizer
        )
    }

    private static let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private func source(_ relative: String) throws -> String {
        try String(contentsOf: Self.sourceRoot.appendingPathComponent(relative), encoding: .utf8)
    }

    // MARK: - 1. Pairing needs an explicit yes (P0)

    func testDeepLinkAndQRNeverPairUntilConfirmedAndCancelKeepsVaultAndRelay() throws {
        let dir = try makeTempDir()
        let mac = try makeSync(in: dir.appendingPathComponent("mac"))
        mac.setupNewVault()
        mac.relayURLString = "https://relay.example.com"
        let uri = try XCTUnwrap(mac.pairingURI)

        // A fresh iPhone: the link only shows a preview.
        let fresh = try makeSync(in: dir.appendingPathComponent("fresh"))
        XCTAssertTrue(fresh.preparePairing(from: uri))
        XCTAssertFalse(fresh.isConnected, "Opening a tell-sync:// link must never pair silently")
        XCTAssertNil(fresh.store.key())
        XCTAssertEqual(fresh.relayURLString, TellSyncController.defaultRelayURLString)
        let preview = try XCTUnwrap(fresh.pendingPairing)
        XCTAssertEqual(preview.vaultPrefix, mac.vaultIDPrefix)
        XCTAssertEqual(preview.relayHost, "relay.example.com")
        XCTAssertFalse(preview.alreadyConnected)
        fresh.cancelPairing()
        XCTAssertNil(fresh.pendingPairing)
        XCTAssertFalse(fresh.isConnected)
        XCTAssertEqual(fresh.relayURLString, TellSyncController.defaultRelayURLString)

        // An iPhone with its own vault: cancelling leaves vault and relay exactly as they were.
        let connected = try makeSync(in: dir.appendingPathComponent("connected"))
        connected.setupNewVault()
        connected.relayURLString = "https://own-relay.example.org"
        let ownWords = connected.words
        let ownVault = try XCTUnwrap(connected.store.key()?.vaultID)
        XCTAssertTrue(connected.preparePairing(from: uri))
        let replace = try XCTUnwrap(connected.pendingPairing)
        XCTAssertTrue(replace.alreadyConnected)
        XCTAssertFalse(replace.isSameVault)
        connected.cancelPairing()
        XCTAssertEqual(connected.words, ownWords)
        XCTAssertEqual(connected.store.key()?.vaultID, ownVault)
        XCTAssertEqual(connected.relayURLString, "https://own-relay.example.org")

        // A QR scan takes the same path; only the explicit confirmation replaces the vault.
        XCTAssertTrue(connected.preparePairing(from: uri))
        XCTAssertTrue(connected.confirmPairing(expected: try XCTUnwrap(connected.pendingPairing)))
        XCTAssertEqual(connected.words, mac.words)
        XCTAssertEqual(connected.relayURLString, "https://relay.example.com")
        XCTAssertNil(connected.pendingPairing)
        XCTAssertFalse(connected.confirmPairing(expected: replace), "Nothing pending: nothing applied")

        // Invalid input never produces a preview.
        XCTAssertFalse(fresh.preparePairing(from: "only three words"))
        XCTAssertNil(fresh.pendingPairing)
        XCTAssertNotNil(fresh.errorMessage)

        // Every entry point goes through the preview; no silent pairing API is left.
        let app = try source("HEXMobile/HEXMobileApp.swift")
        let view = try source("HEXMobile/Tell/TellDeviceSyncView.swift")
        let controller = try source("HEXMobile/Tell/TellSyncController.swift")
        XCTAssertTrue(app.contains("companion.sync.preparePairing(from: url.absoluteString)"))
        XCTAssertFalse(app.contains("pair(from:"))
        XCTAssertFalse(view.contains(".pair(from:"))
        XCTAssertTrue(view.contains("Bestehenden Sync ersetzen"))
        XCTAssertFalse(controller.contains("func pair(from"))
        // Sync words never travel over Universal Clipboard and expire.
        XCTAssertTrue(view.contains(".localOnly: true"))
        XCTAssertTrue(view.contains(".expirationDate: Date().addingTimeInterval(120)"))
        XCTAssertFalse(view.contains("UIPasteboard.general.string = sync.phraseText"))
    }

    // MARK: - 2. German strings resolve (13 leaks + 5 VoiceOver strings)

    func testAllThirteenFixedStringsAndKeyViewLabelsResolveToGerman() throws {
        let catalog = try JSONSerialization.jsonObject(
            with: Data(contentsOf: Self.sourceRoot.appendingPathComponent("HEXMobile/Localizable.xcstrings"))
        ) as? [String: Any]
        let strings = try XCTUnwrap(catalog?["strings"] as? [String: Any])
        func german(_ key: String) -> String? {
            let entry = strings[key] as? [String: Any]
            let de = (entry?["localizations"] as? [String: Any])?["de"] as? [String: Any]
            return (de?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        let deBundle = try XCTUnwrap(Bundle.main.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))

        // (file, literal as written in Swift, catalog key)
        let fixed: [(String, String, String)] = [
            ("HEXMobile/Onboarding.swift", "Tap the Tell key and say it.", "Tap the Tell key and say it."),
            ("HEXMobile/Onboarding.swift", "Tell listens only after you tap the Tell key.", "Tell listens only after you tap the Tell key."),
            ("HEXMobile/Onboarding.swift", "The Tell keyboard dictates with Apple's speech recognition until it downloads.",
             "The Tell keyboard dictates with Apple's speech recognition until it downloads."),
            ("HEXMobile/Onboarding.swift", "Switch to Tell with \\(Image(systemName: \"globe\")), then tap the Tell key.",
             "Switch to Tell with %@, then tap the Tell key."),
            ("HEXMobile/Onboarding.swift", "That wasn't Tell. Tap the Tell key on the Tell keyboard.", "That wasn't Tell. Tap the Tell key on the Tell keyboard."),
            ("HEXMobile/Onboarding.swift", "Don't see the Tell key? Tap \\(Image(systemName: \"globe\")) until the Tell keyboard appears.",
             "Don't see the Tell key? Tap %@ until the Tell keyboard appears."),
            ("HEXMobile/Onboarding.swift", "Tap the Tell key in any app to talk.", "Tap the Tell key in any app to talk."),
            ("HEXMobile/Onboarding.swift", "Add the Tell keyboard in Settings.", "Add the Tell keyboard in Settings."),
            ("HEXMobile/Onboarding.swift", "Use the Tell keyboard once to finish.", "Use the Tell keyboard once to finish."),
            ("HEXMobile/TranslateDictationRow.swift", "Dictate once with the Tell keyboard, then check back here.",
             "Dictate once with the Tell keyboard, then check back here."),
            ("HEXMobile/TranslateDictationRow.swift", "Change the spoken language from the Tell key.", "Change the spoken language from the Tell key."),
            ("HEXMobile/KeyboardParakeetDownload.swift", "Downloads after you first use the Tell keyboard.", "Downloads after you first use the Tell keyboard."),
            ("HEXMobile/KeyboardParakeetDownload.swift", "New: Tell's own speech model", "New: Tell's own speech model"),
        ]
        XCTAssertEqual(fixed.count, 13)
        for (file, literal, key) in fixed {
            XCTAssertTrue(try source(file).contains("\"\(literal)\""), "\(file) uses \(literal)")
            let value = try XCTUnwrap(german(key), "catalog has German for \(key)")
            XCTAssertNotEqual(value, key)
            XCTAssertEqual(deBundle.localizedString(forKey: key, value: "MISSING", table: nil), value, "de.lproj resolves \(key)")
            XCTAssertFalse(value.contains("—") || value.contains("–"), value)
        }
        // The mixed keys that had no German entry are gone from those files.
        for file in ["HEXMobile/Onboarding.swift", "HEXMobile/TranslateDictationRow.swift", "HEXMobile/KeyboardParakeetDownload.swift"] {
            let text = try source(file)
            for leak in ["the Tell-Taste", "the Tell-Tastatur", "Tells own"] {
                XCTAssertFalse(text.contains(leak), "\(file) still has \(leak)")
            }
        }

        // HexKeyViews: every VoiceOver label, hint and custom action is localized and German.
        let keyViews = try source("HEXShared/FullKeyboard/HexKeyViews.swift")
        // Raw literals left are German on purpose; nothing English is assigned without `String(localized:)`.
        let rawLiteral = try NSRegularExpression(pattern: #"(?:accessibilityLabel|accessibilityHint) = "([^"]*)"|UIAccessibilityCustomAction\(name: "([^"]*)""#)
        let raw = rawLiteral.matches(in: keyViews, range: NSRange(keyViews.startIndex..., in: keyViews)).compactMap { match in
            [1, 2].compactMap { Range(match.range(at: $0), in: keyViews).map { String(keyViews[$0]) } }.first
        }
        XCTAssertEqual(raw, ["Tippen zum Diktieren, halten zum Sprechen, wischen für Stile"], "HexKeyViews has 0 English labels")
        let expected = [
            "Dictation styles": "Diktierstile",
            "Changes the dictation style": "Ändert den Diktierstil",
            "Cancel dictation": "Diktat abbrechen",
            "Done": "Fertig",
            "Style: %@": "Stil: %@",
        ]
        for (key, value) in expected {
            XCTAssertEqual(german(key), value)
            XCTAssertEqual(deBundle.localizedString(forKey: key, value: "MISSING", table: nil), value)
        }
        for literal in ["Dictation styles", "Changes the dictation style", "Cancel dictation", "Done", "Style: \\(style.label)"] {
            XCTAssertTrue(keyViews.contains("String(localized: \"\(literal)\")"), literal)
        }

        // No em or en dash in the strings this build touched.
        for file in ["HEXMobile/Tell/TellDeviceSyncView.swift", "HEXMobile/Tell/TellSyncController.swift", "HEXMobile/HexIntents.swift"] {
            let text = try source(file)
            XCTAssertFalse(text.contains("—") || text.contains("–"), file)
        }
        let controllerText = try source("HEXMobile/Tell/TellSyncController.swift")
        let literal = try NSRegularExpression(pattern: #""[^"\n]*""#)
        let literals = literal.matches(in: controllerText, range: NSRange(controllerText.startIndex..., in: controllerText))
            .compactMap { Range($0.range, in: controllerText).map { String(controllerText[$0]) } }
        XCTAssertFalse(literals.contains { $0.contains("Transport") }, "no transport jargon in German copy")
        XCTAssertFalse(try source("HEXMobile/HexIntents.swift").contains("vorwärmen"))
    }

    // MARK: - 3. KeyboardProbeLog on a bad disk

    func testKeyboardProbeLogWriteErrorsCompleteWithoutCrashing() throws {
        let dir = try makeTempDir()
        let url = dir.appendingPathComponent("probe.log")

        let log = KeyboardProbeLog(url: url)
        log.write("first")
        log.write("second")
        let written = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(written.contains("first") && written.contains("second"))

        // Read-only file: the line is lost, the keyboard keeps running.
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        let before = try Data(contentsOf: url)
        log.write("third")
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertThrowsError(try KeyboardProbeLog.append(Data("x\n".utf8), to: url))

        // A directory where the file should be, and a folder that can't be written.
        let folder = dir.appendingPathComponent("folder.log", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        KeyboardProbeLog(url: folder).write("into a directory")
        let locked = dir.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        KeyboardProbeLog(url: locked.appendingPathComponent("probe.log")).write("into a locked folder")
        XCTAssertFalse(FileManager.default.fileExists(atPath: locked.appendingPathComponent("probe.log").path))

        // Only the throwing FileHandle API is used.
        let code = try source("HEXShared/KeyboardProbeLog.swift")
        XCTAssertFalse(code.contains("handle.seekToEndOfFile()"))
        XCTAssertFalse(code.contains("handle.write(Data("))
        XCTAssertTrue(code.contains("try handle.seekToEnd()"))
        XCTAssertTrue(code.contains("try handle.write(contentsOf: data)"))
    }

    // MARK: - 4. Lossless Mac ↔ iPhone roundtrip (real Mac side)

    private struct MacSide {
        let db: TellDatabase
        let store: TellSyncStore
        let relay: Build22RelayHTTPClient
        let key: SyncKey

        func sync() async throws {
            let transport = TellRelayTransport(baseURL: URL(string: "https://relay.test")!, key: key, client: relay)
            try await SyncDatabaseBridge.sync(db: db, store: store, remotes: [("relay", transport)])
        }

        func meeting(_ id: String) throws -> Meeting? {
            try db.meeting(id).flatMap(MeetingDatabase.meeting)
        }
    }

    private func makeMac(in dir: URL, key: SyncKey, relay: Build22RelayHTTPClient) throws -> MacSide {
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
        let relay = Build22RelayHTTPClient()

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
        let relay = Build22RelayHTTPClient()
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

    // MARK: - 5. Verlauf keeps 5,000 and deletes truthfully

    func testHistoryHoldsFiveThousandAndRemoveFailsTruthfully() throws {
        let dir = try makeTempDir()
        let store = TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir))
        XCTAssertEqual(TellHistoryStore.maxEntries, 5_000)
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        let entries = (0..<5_100).map { TellHistoryEntry(id: "e\($0)", text: "Diktat \($0)", createdAt: base.addingTimeInterval(Double($0)), source: .app) }
        try store.save(Array(entries.prefix(600)))
        XCTAssertEqual(store.load().count, 600, "more than the old 500")
        try store.save(entries)
        XCTAssertEqual(store.load().count, 5_000)
        XCTAssertEqual(store.load().first?.id, "e5099", "newest kept")

        XCTAssertEqual(try store.remove(id: "e5099").count, 4_999)

        // Read-only folder: remove throws and history.json stays as it was.
        let companion = try makeCompanion(in: dir)
        companion.reloadAll()
        let entry = try XCTUnwrap(companion.history.first)
        let before = try Data(contentsOf: store.url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        XCTAssertThrowsError(try store.remove(id: entry.id))
        XCTAssertFalse(companion.deleteHistory(entry))
        XCTAssertTrue(companion.history.contains { $0.id == entry.id }, "still shown, never reported deleted")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        XCTAssertEqual(try Data(contentsOf: store.url), before)
        XCTAssertTrue(companion.deleteHistory(entry))
        XCTAssertFalse(store.load().contains { $0.id == entry.id })
    }

    func testDeletingVerlaufEntryDeletesItsPartialRecordingAndTTLSparesPending() throws {
        let dir = try makeTempDir()
        let recordings = DictationRecordings(directory: dir.appendingPathComponent("Recordings", isDirectory: true),
                                             incompleteDirectory: dir.appendingPathComponent("IncompleteDictations", isDirectory: true))
        let incomplete = try recordings.resolvedIncompleteDirectory()
        try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
        func wav(_ name: String) throws -> URL {
            let url = incomplete.appendingPathComponent(name)
            try Data(repeating: 1, count: 64).write(to: url)
            return url
        }
        // A kept partial whose text is the Verlauf entry `kb-job-1`.
        let kept = try wav("hex-dictation-1-A.wav")
        try recordings.begin(kept, startedAt: 0, keyboardJobID: "job-1")
        let entryID = KeyboardInterruptedRecording.historyEntryID(jobID: "job-1")
        try recordings.release(kept, historyEntryID: entryID)
        // One still waiting for recovery (has its note), and an older kept one without a sidecar.
        let pending = try wav("hex-dictation-2-B.wav")
        try recordings.begin(pending, startedAt: 0, keyboardJobID: nil)
        let legacy = try wav("hex-dictation-3-C.wav")

        let companion = try makeCompanion(in: dir)
        XCTAssertTrue(companion.recordDictation(id: entryID, text: "Teilweise", source: .keyboard))
        let entry = try XCTUnwrap(companion.history.first { $0.id == entryID })
        XCTAssertTrue(companion.deleteHistory(entry, recordings: recordings))
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path), "its partial recording goes with the entry")
        XCTAssertFalse(FileManager.default.fileExists(atPath: DictationRecordings.entryURL(for: kept).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))

        // The app-made entry ID still finds a kept partial without a sidecar.
        XCTAssertTrue(companion.recordDictation(id: "app-hex-dictation-3-C", text: "Alt", source: .app))
        // TTL: 14 days for kept partials; pending recordings are never touched.
        let old = Date().addingTimeInterval(-15 * 24 * 60 * 60)
        for url in [legacy, pending] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        let fresh = try wav("hex-dictation-4-D.wav")
        recordings.pruneKeptPartials()
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path), "never an unrecovered recording")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        try recordings.removeKeptPartial(historyEntryID: "app-hex-dictation-4-D")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
    }

    // MARK: - 6. Key rotation never claims a wipe that failed

    func testKeyRotationWipeFailureSurfacesRetryableErrorInsteadOfSuccess() async throws {
        let dir = try makeTempDir()
        let sync = try makeSync(in: dir)
        sync.setupNewVault()
        sync.relayURLString = "https://relay.test"
        let oldWords = sync.words

        await sync.rotateKey(httpClient: FailingHTTPClient())
        XCTAssertNotEqual(sync.words, oldWords, "the new key is active")
        XCTAssertNil(sync.statusMessage, "no success claim")
        XCTAssertTrue(sync.errorMessage?.contains("ließ sich aber nicht leeren") == true, sync.errorMessage ?? "")
        XCTAssertTrue(sync.hasUnwipedOldVault)

        let relay = Build22RelayHTTPClient()
        await sync.retryOldVaultWipe(httpClient: relay)
        XCTAssertNil(sync.errorMessage)
        XCTAssertTrue(sync.statusMessage?.contains("alte Tresor auf dem Tell Relay ist geleert") == true)
        XCTAssertFalse(sync.hasUnwipedOldVault)
        XCTAssertGreaterThan(relay.requestCount, 0)
    }

    // MARK: - 7. „Für Abgleich freigeben“ only for „Wiederhergestellt“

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

    // MARK: - 8. A failed summary says so

    func testSummaryFailureSurfacesErrorNotTranscriptTooShort() async throws {
        let dir = try makeTempDir()
        let failing = try makeCompanion(in: dir, summarizer: { TellMeetingSummarizer(enricher: ThrowingEnricher()) })
        XCTAssertTrue(failing.addMeeting(TellMeeting(
            id: "s1", title: "Planung", start: Date(), duration: 120,
            transcript: [TellTranscriptTurn(speaker: "Luca", timestamp: "00:01", text: "Wir beschließen den Release am Dienstag."),
                         TellTranscriptTurn(speaker: "Sam", timestamp: "00:20", text: "Ich schreibe bis Montag die Notizen.")]
        )))
        let outcome = await failing.summarize(id: "s1")
        XCTAssertEqual(outcome, .failed(TellCompanionStore.summaryFailedMessage))
        XCTAssertNotEqual(outcome, .tooShort)
        XCTAssertEqual(failing.summaryErrors["s1"], TellCompanionStore.summaryFailedMessage)
        XCTAssertNil(failing.meetings.first?.summary)
        let falseResult = await failing.summarizeMeeting(id: "s1")
        XCTAssertFalse(falseResult)

        XCTAssertTrue(failing.addMeeting(TellMeeting(id: "empty", title: "Leer", start: Date())))
        let empty = await failing.summarize(id: "empty")
        XCTAssertEqual(empty, .tooShort)
        XCTAssertNil(failing.summaryErrors["empty"])
        // The view tells the two apart.
        let view = try source("HEXMobile/Tell/TellMeetingsView.swift")
        XCTAssertTrue(view.contains("companion.summaryErrors[current.id]"))
        XCTAssertTrue(view.contains("== .tooShort"))
    }

    // MARK: - 9. Astra P0: confirmation applies exactly the request shown; background drops it

    func testConfirmAppliesOnlyTheShownRequestAndLeavingForegroundDropsIt() throws {
        let dir = try makeTempDir()
        let macA = try makeSync(in: dir.appendingPathComponent("macA"))
        macA.setupNewVault()
        let uriA = try XCTUnwrap(macA.pairingURI)
        let macB = try makeSync(in: dir.appendingPathComponent("macB"))
        macB.setupNewVault()
        macB.relayURLString = "https://evil.example.net"
        let uriB = try XCTUnwrap(macB.pairingURI)

        let phone = try makeSync(in: dir.appendingPathComponent("phone"))
        // A is shown, B arrives meanwhile (a second link or scan): confirming A never writes B.
        XCTAssertTrue(phone.preparePairing(from: uriA))
        let shownA = try XCTUnwrap(phone.pendingPairing)
        XCTAssertTrue(phone.preparePairing(from: uriB))
        XCTAssertNotEqual(phone.pendingPairing?.id, shownA.id)
        XCTAssertFalse(phone.confirmPairing(expected: shownA))
        XCTAssertFalse(phone.isConnected)
        XCTAssertNil(phone.store.key())
        XCTAssertEqual(phone.relayURLString, TellSyncController.defaultRelayURLString, "B's relay never applied")
        XCTAssertNil(phone.pendingPairing)
        XCTAssertNotNil(phone.errorMessage)

        // The same link twice is two requests: an old confirmation never applies a newer one.
        XCTAssertTrue(phone.preparePairing(from: uriA))
        let first = try XCTUnwrap(phone.pendingPairing)
        XCTAssertTrue(phone.preparePairing(from: uriA))
        XCTAssertFalse(phone.confirmPairing(expected: first))
        XCTAssertFalse(phone.isConnected)

        // Leaving the foreground drops the dialog's request.
        XCTAssertTrue(phone.preparePairing(from: uriA))
        let beforeBackground = try XCTUnwrap(phone.pendingPairing)
        phone.sceneLeftForeground()
        XCTAssertNil(phone.pendingPairing)
        XCTAssertFalse(phone.confirmPairing(expected: beforeBackground))
        XCTAssertFalse(phone.isConnected)

        // The request shown and confirmed is applied.
        XCTAssertTrue(phone.preparePairing(from: uriA))
        XCTAssertTrue(phone.confirmPairing(expected: try XCTUnwrap(phone.pendingPairing)))
        XCTAssertEqual(phone.words, macA.words)

        // Wiring: the app drops it on every change away from `.active`, the dialog passes what it shows.
        let app = try source("HEXMobile/HEXMobileApp.swift")
        XCTAssertTrue(app.contains("if old == .active && phase != .active {\n                        companion.sync.sceneLeftForeground()"))
        let view = try source("HEXMobile/Tell/TellDeviceSyncView.swift")
        XCTAssertTrue(view.contains("sync.confirmPairing(expected: pending)"))
        XCTAssertFalse(view.contains("sync.confirmPairing()"))
    }

    // MARK: - 10. Neon D-022: the pairing dialog says what happens

    func testPairingDialogCopyForSameVaultNewRelayAndReplacement() throws {
        let dir = try makeTempDir()
        let mac = try makeSync(in: dir.appendingPathComponent("mac"))
        mac.setupNewVault()
        let plainURI = try XCTUnwrap(mac.pairingURI)
        mac.relayURLString = "https://relay.example.com"
        let relayURI = try XCTUnwrap(mac.pairingURI)

        // Same vault, nothing new: only „OK“, never a red replace button.
        let phone = try makeSync(in: dir.appendingPathComponent("phone"))
        XCTAssertTrue(phone.preparePairing(from: plainURI))
        XCTAssertTrue(phone.confirmPairing(expected: try XCTUnwrap(phone.pendingPairing)))
        XCTAssertTrue(phone.preparePairing(from: plainURI))
        var pending = try XCTUnwrap(phone.pendingPairing)
        XCTAssertTrue(pending.isSameVault)
        XCTAssertFalse(pending.changesRelay)
        var dialog = TellDeviceSyncView.pairingDialog(for: pending, currentVault: phone.vaultIDPrefix, activeRelayHost: "sync.usetell.app")
        XCTAssertEqual(dialog.title, "Schon gekoppelt")
        XCTAssertNil(dialog.confirmTitle, "only OK")
        XCTAssertFalse(dialog.isDestructive)
        XCTAssertEqual(dialog.message, "Dieses iPhone gleicht schon mit Tresor \(pending.vaultPrefix) ab. Es ändert sich nichts. Relay: sync.usetell.app.")
        phone.cancelPairing()

        // Same vault with a new relay: „Relay übernehmen“, the new host named as such.
        XCTAssertTrue(phone.preparePairing(from: relayURI))
        pending = try XCTUnwrap(phone.pendingPairing)
        XCTAssertTrue(pending.isSameVault && pending.changesRelay)
        dialog = TellDeviceSyncView.pairingDialog(for: pending, currentVault: phone.vaultIDPrefix, activeRelayHost: "sync.usetell.app")
        XCTAssertEqual(dialog.confirmTitle, "Relay übernehmen")
        XCTAssertFalse(dialog.isDestructive)
        XCTAssertTrue(dialog.message.contains("Neuer Relay-Server: relay.example.com."))
        XCTAssertTrue(dialog.message.contains(TellDeviceSyncView.ownMacWarning))
        let vault = phone.store.key()?.vaultID
        XCTAssertTrue(phone.confirmPairing(expected: pending))
        XCTAssertEqual(phone.relayURLString, "https://relay.example.com")
        XCTAssertEqual(phone.store.key()?.vaultID, vault)

        // Another vault on a connected iPhone: a clear, red replacement with the full consequence.
        let other = try makeSync(in: dir.appendingPathComponent("other"))
        other.setupNewVault()
        XCTAssertTrue(phone.preparePairing(from: try XCTUnwrap(other.pairingURI)))
        pending = try XCTUnwrap(phone.pendingPairing)
        dialog = TellDeviceSyncView.pairingDialog(for: pending, currentVault: phone.vaultIDPrefix, activeRelayHost: "relay.example.com")
        XCTAssertEqual(dialog.title, "Bestehenden Sync ersetzen?")
        XCTAssertEqual(dialog.confirmTitle, "Bestehenden Sync ersetzen")
        XCTAssertTrue(dialog.isDestructive)
        XCTAssertEqual(
            dialog.message,
            "Der bisherige Sync-Schlüssel (Tresor \(try XCTUnwrap(phone.vaultIDPrefix))) wird ersetzt. Wörterbuch, Snippets und Standard-Meetings dieses iPhones werden künftig mit dem neuen Tresor \(pending.vaultPrefix) abgeglichen. Relay: relay.example.com. Kopple nur, wenn Link oder QR-Code von deinem eigenen Mac stammen."
        )
        phone.cancelPairing()

        // Relay off and the link sets none: no relay line at all. A link that turns the relay on names its host.
        phone.relayEnabled = false
        XCTAssertTrue(phone.preparePairing(from: try XCTUnwrap(other.pairingURI)))
        dialog = TellDeviceSyncView.pairingDialog(for: try XCTUnwrap(phone.pendingPairing), currentVault: phone.vaultIDPrefix, activeRelayHost: nil)
        XCTAssertFalse(dialog.message.contains("Relay"))
        XCTAssertTrue(phone.preparePairing(from: relayURI))
        XCTAssertTrue(try XCTUnwrap(phone.pendingPairing).changesRelay, "a link that switches the relay on is a change")

        let view = try source("HEXMobile/Tell/TellDeviceSyncView.swift")
        XCTAssertFalse(view.contains("Koppel nur"))
        XCTAssertTrue(view.contains("Kopple nur, wenn Link oder QR-Code von deinem eigenen Mac stammen."))
        XCTAssertFalse(view.contains("—") || view.contains("–"))
    }

    // MARK: - 11. Astra P1: the old-vault wipe is bound to its relay and survives a relaunch

    func testOldVaultWipeIsBoundToOriginalRelayAndSurvivesRelaunch() async throws {
        let dir = try makeTempDir()
        let syncDir = dir.appendingPathComponent("sync", isDirectory: true)
        let defaults = try makeDefaults()
        let sync = TellSyncController(directory: syncDir, defaults: defaults)
        sync.bonjourEnabled = false
        sync.setupNewVault()
        sync.relayURLString = "https://old-relay.test"
        let oldVault = try XCTUnwrap(sync.store.key()?.vaultID)
        await sync.rotateKey(httpClient: FailingHTTPClient())
        XCTAssertTrue(sync.hasUnwipedOldVault)
        XCTAssertEqual(sync.pendingVaultWipes.map(\.relayURL), ["https://old-relay.test"])
        XCTAssertEqual(sync.pendingVaultWipes.first?.vaultPrefix, String(oldVault.prefix(8)))

        // The relay URL changes, Tell relaunches: the job is still there, for the original relay.
        sync.relayURLString = "https://new-relay.test"
        let relaunched = TellSyncController(directory: syncDir, defaults: defaults)
        XCTAssertTrue(relaunched.hasUnwipedOldVault, "kept across a relaunch")
        XCTAssertEqual(relaunched.pendingVaultWipes.map(\.relayURL), ["https://old-relay.test"])

        let relay = Build22RelayHTTPClient()
        await relaunched.retryOldVaultWipe(httpClient: relay)
        XCTAssertFalse(relaunched.hasUnwipedOldVault)
        XCTAssertGreaterThan(relay.requestCount, 0)
        XCTAssertEqual(Set(relay.hosts), ["old-relay.test"], "never the relay URL set later")
        XCTAssertTrue(relay.paths.allSatisfy { $0.contains("/vault/\(oldVault)/") }, "only the old vault")
        XCTAssertFalse(TellSyncController(directory: syncDir, defaults: defaults).hasUnwipedOldVault, "done for good")
    }

    // MARK: - 12. Astra P1: an unreadable meetings-standard.json never becomes tombstones

    func testUnreadableStandardFileBlocksSaveAndSyncInsteadOfTombstones() async throws {
        let dir = try makeTempDir()
        let relay = Build22RelayHTTPClient()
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

    // MARK: - 13. Astra P1: Mac tombstone while the iPhone still transcribes

    func testMacTombstoneWithPendingTranscriptionLocksLocallyAndNeverExportsAgain() async throws {
        let dir = try makeTempDir()
        let relay = Build22RelayHTTPClient()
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

    // MARK: - 14. Astra P1: a folder that can't be deleted after a Mac tombstone stays booked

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

        // Recovery wiring: booked folders are excluded and an unreadable booking stops recovery.
        let recorder = try source("HEXMobile/Tell/TellMeetingRecorder.swift")
        XCTAssertTrue(recorder.contains("guard let removedBySync = companion.foldersPendingDeletion() else { return 0 }"))
        XCTAssertTrue(recorder.contains("+ removedBySync,"))
    }

    // MARK: - 15. Build 21 → Build 22 upgrade keeps `genai` and the Mac's note IDs

    func testBuild21UpgradeAdoptsBaseBeforeProfileSoGenaiAndNoteIDsSurvive() async throws {
        let dir = try makeTempDir()
        let relay = Build22RelayHTTPClient()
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

    // MARK: - 16. Other direction: iPhone edit and delete reach the real Mac; Mac `POINT` removes it here

    func testIPhoneEditAndDeleteReachMacAndMacPointSwitchRemovesFromIPhone() async throws {
        let dir = try makeTempDir()
        let relay = Build22RelayHTTPClient()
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

    // MARK: - 17. Parallel edit during a round keeps the Mac's new note (real Mac, second round)

    func testLocalEditDuringRoundMergesWithNewMacNoteAndSecondRoundConverges() async throws {
        let dir = try makeTempDir()
        let relay = Build22RelayHTTPClient()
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

    // MARK: - 18. Smaller Astra fixes: honest deletes, typing log after paste, Bereit intent

    func testVerlaufEntryStaysWhenItsAudioCannotBeDeleted() throws {
        let dir = try makeTempDir()
        let recordings = DictationRecordings(directory: dir.appendingPathComponent("Recordings", isDirectory: true),
                                             incompleteDirectory: dir.appendingPathComponent("IncompleteDictations", isDirectory: true))
        let incomplete = try recordings.resolvedIncompleteDirectory()
        try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
        let wav = incomplete.appendingPathComponent("hex-dictation-9-Z.wav")
        try Data(repeating: 1, count: 64).write(to: wav)
        try recordings.begin(wav, startedAt: 0, keyboardJobID: "job-9")
        let entryID = KeyboardInterruptedRecording.historyEntryID(jobID: "job-9")
        try recordings.release(wav, historyEntryID: entryID)
        let companion = try makeCompanion(in: dir)
        XCTAssertTrue(companion.recordDictation(id: entryID, text: "Teil", source: .keyboard))
        let entry = try XCTUnwrap(companion.history.first { $0.id == entryID })

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: incomplete.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: incomplete.path) }
        XCTAssertThrowsError(try recordings.removeKeptPartial(historyEntryID: entryID))
        XCTAssertFalse(companion.deleteHistory(entry, recordings: recordings), "never reported deleted while its audio is there")
        XCTAssertTrue(companion.history.contains { $0.id == entryID })
        XCTAssertTrue(companion.historyStore.load().contains { $0.id == entryID })
        XCTAssertTrue(FileManager.default.fileExists(atPath: wav.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: DictationRecordings.entryURL(for: wav).path), "its link stays for the retry")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: incomplete.path)
        XCTAssertTrue(companion.deleteHistory(entry, recordings: recordings))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wav.path))
        XCTAssertFalse(companion.history.contains { $0.id == entryID })
        // Audio already gone (ENOENT) counts as deleted.
        XCTAssertNoThrow(try DictationRecordings.removeIfPresent(wav))
    }

    func testPasteSuppressesPlainTextContextUntilTheFieldChanges() throws {
        let dir = try makeTempDir()
        let store = TypingLogStore(directory: dir)
        let logger = TypingLogger(store: store)
        var field = TypingLogContext(before: "Hallo ", after: "", hasText: true)
        logger.contextSource = { field }
        func info(_ trigger: String) -> TypingLogSessionInfo {
            TypingLogSessionInfo(
                trigger: trigger, surface: "full", traits: TypingLogTraits(), bounds: CGSize(width: 393, height: 262),
                safeArea: .zero, orientation: "portrait", appearance: "light", device: TypingLogSessionInfo.deviceModel,
                system: "26.0", version: "0.2.0", build: "22", locale: "de_DE",
                languages: ["de-DE"], keyboardLanguage: "de-DE", inputMode: "de-DE", fullAccess: true, settings: []
            )
        }
        logger.beginSession(info("appear"))
        field = TypingLogContext(before: "Hallo geheim-Passwort-123", after: "", hasText: true)
        logger.paste(characters: 19)
        for why in ["space", "selection", "trackpad", "suggestion"] { logger.context(why, force: true) }
        logger.endSession(reason: "replaced")
        // A new field: context is logged again.
        field = TypingLogContext(before: "Neues Feld", after: "", hasText: true)
        logger.beginSession(info("field"))
        logger.endSession(reason: "disappear")
        store.waitUntilWritten()

        let text = try TypingLogStore.days(in: dir).map { try String(contentsOf: $0.url, encoding: .utf8) }.joined()
        XCTAssertFalse(text.contains("geheim-Passwort-123"), "pasted text never lands in a context line")
        XCTAssertTrue(text.contains("\"chars\":19"))
        XCTAssertTrue(text.contains("Neues Feld"), "the next field logs its context again")
        XCTAssertTrue(text.contains("Hallo "), "context before the paste stays")
        let keyboard = try source("HEXShared/FullKeyboard/View/FullKeyboardView+FullAccess.swift")
        XCTAssertTrue(keyboard.contains("typingLog?.paste(characters: text.count)"))
        XCTAssertFalse(keyboard.contains("typingLog?.context(\"paste\")"))
    }

    func testTypingLogListAndDeleteErrorsAreReportedNotHidden() throws {
        let dir = try makeTempDir()
        let logs = dir.appendingPathComponent("TypingLogs", isDirectory: true)
        XCTAssertEqual(PrivacySettingsPage.typingLogState(in: logs).hasFiles, false, "no folder: no logs, no error")
        XCTAssertNil(PrivacySettingsPage.typingLogState(in: logs).error)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: logs.appendingPathComponent("2026-12-04.\(TypingLogStore.fileExtension)"))
        XCTAssertFalse(TypingLogStore.days(in: logs).isEmpty)

        // A folder that can't be deleted from: the error is said, the delete action stays.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: logs.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: logs.path) }
        XCTAssertEqual(PrivacySettingsPage.deleteTypingLogs(in: logs), PrivacySettingsPage.typingLogsNotDeleted)
        XCTAssertTrue(PrivacySettingsPage.typingLogState(in: logs).hasFiles)
        // A folder that can't be listed is never „no logs“.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: logs.path)
        XCTAssertThrowsError(try TypingLogStore.listDays(in: logs))
        let state = PrivacySettingsPage.typingLogState(in: logs)
        XCTAssertTrue(state.hasFiles)
        XCTAssertEqual(state.error, PrivacySettingsPage.typingLogsUnreadable)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: logs.path)
        XCTAssertNil(PrivacySettingsPage.deleteTypingLogs(in: logs))
        XCTAssertEqual(PrivacySettingsPage.typingLogState(in: logs).hasFiles, false)
    }

    func testBereitIntentSucceedsOnlyWithARunningKeepalive() throws {
        XCTAssertEqual(DictationController.warmIntentResult(isWarm: true, keepaliveRunning: true, failed: false), "")
        XCTAssertNil(DictationController.warmIntentResult(isWarm: true, keepaliveRunning: false, failed: false),
                     "ten quiet seconds without a running microphone are no success")
        XCTAssertNil(DictationController.warmIntentResult(isWarm: false, keepaliveRunning: true, failed: false))
        XCTAssertNil(DictationController.warmIntentResult(isWarm: true, keepaliveRunning: true, failed: true))
        let controller = try source("HEXMobile/DictationController.swift")
        XCTAssertTrue(controller.contains("keepaliveRunning: audio.isKeepaliveRunning"))
        XCTAssertFalse(controller.contains("return isFailedPhase ? nil : \"\""))
    }

    // MARK: - 19. Neon D-022: Verlauf on weak hardware

    func testVerlaufGroupsComeFromTheStoreAndTicksStayOutOfTheList() throws {
        let dir = try makeTempDir()
        let companion = try makeCompanion(in: dir)
        let base = Date().addingTimeInterval(-3 * 24 * 60 * 60)
        companion.history = (0..<5_000).map {
            TellHistoryEntry(id: "e\($0)", text: "Diktat \($0)", createdAt: base.addingTimeInterval(Double($0) * 50), source: .app)
        }
        XCTAssertEqual(companion.historyGroups.flatMap(\.items).count, 5_000)
        XCTAssertEqual(companion.historyGroups.map(\.items.count), TellDayGroup.make(companion.history, date: \.createdAt).map(\.items.count))
        companion.history.removeAll { $0.id == "e0" }
        XCTAssertEqual(companion.historyGroups.flatMap(\.items).count, 4_999, "made again only when history changes")

        let view = try source("HEXMobile/Tell/TellVerlaufView.swift")
        let main = String(view[..<view.range(of: "enum TellStageMode")!.lowerBound])
        XCTAssertFalse(main.contains("TellDayGroup.make"), "no grouping in body")
        XCTAssertTrue(main.contains("companion.historyGroups"))
        XCTAssertFalse(view.contains("Array(group.items.enumerated())"), "no eager array over a day's rows")
        XCTAssertFalse(main.contains("SettingsCard {\n                        ForEach"))
        XCTAssertTrue(main.contains("TellVerlaufStatusPillBar("))
        XCTAssertTrue(main.contains("TellVerlaufStageBar(dictation: dictation)"))
        // The 1-second values are read only inside their own views.
        for tick in ["recordingWholeSeconds", "keyboardSessionDisplayRemaining", "loudnessDB"] {
            XCTAssertFalse(main.contains(tick), "\(tick) never invalidates the list")
            XCTAssertTrue(view.contains(tick), tick)
        }
    }

    // MARK: - 20. Astra Re-Check #1 (P0): a Mac tombstone wins over an edit made here during the round

    func testMacDeleteWinsOverLocalEditDuringRoundAndNeverComesBack() async throws {
        let dir = try makeTempDir()
        let relay = Build22RelayHTTPClient()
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

    // MARK: - 21. Astra Re-Check #1 (P1): the vault in use is never wiped

    func testOldVaultWipeNeverEmptiesTheActiveVaultOrRunsOnAnUnreadableKey() async throws {
        let dir = try makeTempDir()
        let relay = Build22RelayHTTPClient()
        let jobs = FakeSecureItem()
        let syncDir = dir.appendingPathComponent("sync", isDirectory: true)
        let sync = TellSyncController(directory: syncDir, defaults: try makeDefaults(), wipeJobs: jobs)
        sync.bonjourEnabled = false
        sync.setupNewVault()
        sync.relayURLString = "https://relay.test"
        let companion = try makeCompanion(in: dir, sync: sync)
        XCTAssertTrue(companion.addTerm("Nordstern"))
        await sync.syncNow(companion: companion, httpClient: relay, discoverSeconds: 0)
        let active = try XCTUnwrap(sync.store.key())
        let onRelay = relay.allBlobs().count
        XCTAssertGreaterThan(onRelay, 0)

        // Tell died after saving the job and before the key changed: the job names the vault still in use.
        let stale = TellSyncController.PendingVaultWipe(id: "stale", relayURL: "https://relay.test", oldKeyRoot: active.rootData,
                                                        vaultPrefix: String(active.vaultID.prefix(8)))
        jobs.data = try JSONEncoder().encode([stale])
        let relaunched = TellSyncController(directory: syncDir, defaults: try makeDefaults(), wipeJobs: jobs)
        relaunched.bonjourEnabled = false
        relaunched.relayURLString = "https://relay.test"
        XCTAssertTrue(relaunched.hasUnwipedOldVault)
        let requestsBefore = relay.requestCount
        await relaunched.retryOldVaultWipe(httpClient: relay)
        XCTAssertEqual(relay.requestCount, requestsBefore, "not one request against the active vault")
        XCTAssertEqual(relay.allBlobs().count, onRelay)
        XCTAssertTrue(relaunched.statusMessage?.contains("auf dem Tell Relay wurde nichts gelöscht") == true, relaunched.statusMessage ?? "")
        XCTAssertFalse(relaunched.hasUnwipedOldVault, "the job that never applied is dropped")
        XCTAssertNil(jobs.data)

        // A real rotation whose wipe failed; then the active key can't be read: nothing is wiped, the job stays.
        await relaunched.rotateKey(httpClient: FailingHTTPClient())
        XCTAssertEqual(relaunched.pendingVaultWipes.count, 1)
        let keyURL = syncDir.appendingPathComponent("sync.key")
        let goodKey = try Data(contentsOf: keyURL)
        try Data("kaputt".utf8).write(to: keyURL)
        let beforeUnreadable = relay.requestCount
        await relaunched.retryOldVaultWipe(httpClient: relay)
        XCTAssertEqual(relay.requestCount, beforeUnreadable)
        XCTAssertEqual(relay.allBlobs().count, onRelay)
        XCTAssertTrue(relaunched.errorMessage?.contains("Es wurde nichts gelöscht") == true, relaunched.errorMessage ?? "")
        XCTAssertEqual(relaunched.pendingVaultWipes.count, 1)

        // Readable again (the new key): the old vault is emptied.
        try goodKey.write(to: keyURL)
        await relaunched.retryOldVaultWipe(httpClient: relay)
        XCTAssertGreaterThan(relay.requestCount, beforeUnreadable)
        XCTAssertEqual(relay.allBlobs().count, 0)
        XCTAssertFalse(relaunched.hasUnwipedOldVault)
    }

    // MARK: - 22. Astra Re-Check #1 (P1): an unreadable wipe-job list is never treated as empty

    func testUnreadableWipeJobListIsNeverOverwritten() async throws {
        let dir = try makeTempDir()
        let jobs = FakeSecureItem()
        let other = SyncKey.random()
        let kept = TellSyncController.PendingVaultWipe(id: "kept", relayURL: "https://elsewhere.test", oldKeyRoot: other.rootData,
                                                       vaultPrefix: String(other.vaultID.prefix(8)))
        let keptData = try JSONEncoder().encode([kept])
        jobs.data = keptData
        jobs.readError = TellKeychainItem.Failure(status: errSecInteractionNotAllowed)
        let sync = TellSyncController(directory: dir.appendingPathComponent("sync", isDirectory: true), defaults: try makeDefaults(), wipeJobs: jobs)
        sync.bonjourEnabled = false
        sync.setupNewVault()
        sync.relayURLString = "https://relay.test"
        XCTAssertTrue(sync.vaultWipesUnreadable)
        XCTAssertTrue(sync.hasUnwipedOldVault, "the retry stays offered")

        let words = sync.words
        await sync.rotateKey(httpClient: FailingHTTPClient())
        XCTAssertEqual(sync.words, words, "no key change without the job on record")
        XCTAssertNotNil(sync.errorMessage)
        await sync.retryOldVaultWipe(httpClient: FailingHTTPClient())
        XCTAssertTrue(sync.errorMessage?.contains("nicht lesen") == true, sync.errorMessage ?? "")
        XCTAssertEqual(jobs.writes, 0, "a list that can't be read is never written over")
        XCTAssertEqual(jobs.data, keptData)

        // Garbage in the item is unreadable too.
        jobs.readError = nil
        jobs.data = Data("kaputt".utf8)
        await sync.rotateKey(httpClient: FailingHTTPClient())
        XCTAssertEqual(sync.words, words)
        XCTAssertEqual(jobs.writes, 0)

        // Readable again: the new job joins the one already there.
        jobs.data = keptData
        await sync.rotateKey(httpClient: FailingHTTPClient())
        XCTAssertNotEqual(sync.words, words)
        let stored = try JSONDecoder().decode([TellSyncController.PendingVaultWipe].self, from: try XCTUnwrap(jobs.data))
        XCTAssertEqual(stored.map(\.id).first, "kept")
        XCTAssertEqual(stored.count, 2)
        XCTAssertFalse(sync.vaultWipesUnreadable)

        // The real Keychain: only „no item“ is empty.
        XCTAssertNil(try TellKeychainItem(service: "app.usetell.tell.tests", account: UUID().uuidString).read())
    }

    // MARK: - 23. Astra Re-Check #1 (P1): a new relay URL starts its cursor from zero

    func testTakingOverAnotherRelayResetsCursorSoAnEmptyRelayGetsEveryBlob() async throws {
        let dir = try makeTempDir()
        let relayA = Build22RelayHTTPClient()
        let relayB = Build22RelayHTTPClient()
        let phoneSync = try makeSync(in: dir.appendingPathComponent("phone"))
        phoneSync.setupNewVault()
        phoneSync.relayURLString = "https://relay-a.test"
        let key = try XCTUnwrap(phoneSync.store.key())
        let phone = try makeCompanion(in: dir.appendingPathComponent("phone"), sync: phoneSync)
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "s1", title: "Planung", start: Date(timeIntervalSince1970: 1_780_000_000), duration: 60)))
        XCTAssertTrue(phone.addTerm("Nordstern"))
        await phoneSync.syncNow(companion: phone, httpClient: relayA, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        let onA = relayA.allBlobs().count
        XCTAssertGreaterThan(onA, 0)

        // „Relay übernehmen“: same vault, relay B.
        let uri = SyncPairing(key: key, relay: URL(string: "https://relay-b.test")!).uri
        XCTAssertTrue(phoneSync.preparePairing(from: uri))
        let pending = try XCTUnwrap(phoneSync.pendingPairing)
        XCTAssertTrue(pending.isSameVault && pending.changesRelay)
        XCTAssertTrue(phoneSync.confirmPairing(expected: pending))
        XCTAssertEqual(phoneSync.relayURLString, "https://relay-b.test")
        await phoneSync.syncNow(companion: phone, httpClient: relayB, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        XCTAssertEqual(relayB.allBlobs().count, onA, "the empty relay B gets every blob relay A has")

        // A device that only knows relay B gets everything.
        let otherDir = dir.appendingPathComponent("other")
        let otherSync = try makeSync(in: otherDir)
        XCTAssertTrue(otherSync.preparePairing(from: uri))
        XCTAssertTrue(otherSync.confirmPairing(expected: try XCTUnwrap(otherSync.pendingPairing)))
        let other = try makeCompanion(in: otherDir, sync: otherSync)
        await otherSync.syncNow(companion: other, httpClient: relayB, discoverSeconds: 0)
        XCTAssertNil(otherSync.errorMessage, otherSync.errorMessage ?? "")
        XCTAssertTrue(other.meetings.contains { $0.id == "s1" })
        XCTAssertTrue(other.words.contains { $0.written == "Nordstern" })
        XCTAssertEqual(try String(contentsOf: TellSyncController.relayStateBindingURL(in: phoneSync.store.dir), encoding: .utf8),
                       "https://relay-b.test")
    }

    // MARK: - 24. Astra Re-Check #1 (P1): an unreadable `.entry` link never falls back to `app-…`

    func testUnreadableEntryLinkKeepsVerlaufEntryAndAFailedLinkKeepsTheNote() throws {
        let dir = try makeTempDir()
        let recordings = DictationRecordings(directory: dir.appendingPathComponent("Recordings", isDirectory: true),
                                             incompleteDirectory: dir.appendingPathComponent("IncompleteDictations", isDirectory: true))
        let incomplete = try recordings.resolvedIncompleteDirectory()
        try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
        let wav = incomplete.appendingPathComponent("hex-dictation-7-X.wav")
        try Data(repeating: 1, count: 64).write(to: wav)
        try recordings.begin(wav, startedAt: 0, keyboardJobID: "job-7")
        let entryID = KeyboardInterruptedRecording.historyEntryID(jobID: "job-7")
        try recordings.release(wav, historyEntryID: entryID)
        let companion = try makeCompanion(in: dir)
        XCTAssertTrue(companion.recordDictation(id: entryID, text: "Teil", source: .keyboard))
        let entry = try XCTUnwrap(companion.history.first { $0.id == entryID })

        // The link exists but can't be read: whose audio this is stays open, so the entry stays.
        let link = DictationRecordings.entryURL(for: wav)
        let linkData = try Data(contentsOf: link)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
        XCTAssertThrowsError(try recordings.removeKeptPartial(historyEntryID: "app-hex-dictation-7-X"), "never the app-… fallback")
        XCTAssertFalse(companion.deleteHistory(entry, recordings: recordings))
        XCTAssertTrue(companion.history.contains { $0.id == entryID })
        XCTAssertTrue(FileManager.default.fileExists(atPath: wav.path))

        // Readable again: entry and audio go together.
        try FileManager.default.removeItem(at: link)
        try linkData.write(to: link)
        XCTAssertTrue(companion.deleteHistory(entry, recordings: recordings))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wav.path))

        // A link that can't be saved keeps the note: the recording stays pending and is never an unlinked kept partial.
        let second = incomplete.appendingPathComponent("hex-dictation-8-Y.wav")
        try Data(repeating: 1, count: 64).write(to: second)
        try recordings.begin(second, startedAt: 1, keyboardJobID: "job-8")
        let blocked = DictationRecordings.entryURL(for: second)
        try FileManager.default.createDirectory(at: blocked.appendingPathComponent("occupied"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try recordings.release(second, historyEntryID: KeyboardInterruptedRecording.historyEntryID(jobID: "job-8")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: DictationRecordings.noteURL(for: second).path), "the note stays")
        XCTAssertEqual(recordings.reconcile(excluding: []).map(\.historyEntryID),
                       [KeyboardInterruptedRecording.historyEntryID(jobID: "job-8")], "recovery saves into the same entry")
        let controller = try source("HEXMobile/DictationController.swift")
        XCTAssertFalse(controller.contains("keptAsAudio ? recordings.release("), "every release handles its failure")
    }

    // MARK: - 25. Astra Re-Check #2 (P1): label and origin of a lock are one entry, saved in one atomic write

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
        let view = try source("HEXMobile/Tell/TellMeetingsView.swift")
        XCTAssertTrue(view.contains("lockFailed = !companion.lockMeeting("), "the UI confirms only a saved lock")
    }

    func testPreBuild22LockRegistryKeepsItsOriginsAndMovesToOneEntryOnTheNextLock() throws {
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

    // MARK: - 26. Astra Re-Check #1 (P2): repeated note lines and day titles

    func testParallelNoteMergeKeepsRepeatedLocalLines() {
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A"], local: ["A", "Ja", "Ja"], remote: ["A", "B"]), ["A", "B", "Ja", "Ja"])
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["Ja"], local: ["Ja", "Ja"], remote: ["Ja", "B"]), ["Ja", "B", "Ja"])
        // The same line added on both sides at once counts once per side's copy, not twice.
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A"], local: ["A", "Ja"], remote: ["A", "Ja"]), ["A", "Ja"])
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A"], local: ["A", "Ja", "Ja"], remote: ["A", "Ja"]), ["A", "Ja", "Ja"])
        // Removed here, still removed.
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A", "Ja", "Ja"], local: ["A", "Ja"], remote: ["A", "Ja", "Ja", "B"]), ["A", "Ja", "B"])
    }

    // MARK: - 27. Astra Re-Check #2

    /// P2: the same copy removed on both sides at once is one deletion, not two.
    func testSharedNoteDeletionIsCountedOnce() {
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A", "A"], local: ["A"], remote: ["A"]), ["A"])
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A", "A", "A"], local: ["A"], remote: ["A", "A"]), ["A"], "max, not sum")
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A", "A"], local: [], remote: ["A"]), [])
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A", "B"], local: ["B"], remote: ["B", "C"]), ["B", "C"])
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A", "A"], local: ["A", "N"], remote: ["A"]), ["A", "N"])
    }

    /// P0: every meeting the Mac removed is barred on disk before it goes, so after a relaunch a late copy of the same
    /// ID is neither imported nor exported.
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

    /// P1: a `.entry` link must be strict UTF-8 and name an ID; otherwise the Verlauf entry stays.
    func testEntryLinkWithInvalidUTF8OrEmptyIDKeepsTheVerlaufEntry() throws {
        let dir = try makeTempDir()
        let recordings = DictationRecordings(directory: dir.appendingPathComponent("Recordings", isDirectory: true),
                                             incompleteDirectory: dir.appendingPathComponent("IncompleteDictations", isDirectory: true))
        let incomplete = try recordings.resolvedIncompleteDirectory()
        try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
        let wav = incomplete.appendingPathComponent("hex-dictation-9-Z.wav")
        try Data(repeating: 1, count: 64).write(to: wav)
        try recordings.begin(wav, startedAt: 0, keyboardJobID: "job-9")
        let entryID = KeyboardInterruptedRecording.historyEntryID(jobID: "job-9")
        try recordings.release(wav, historyEntryID: entryID)
        let companion = try makeCompanion(in: dir)
        XCTAssertTrue(companion.recordDictation(id: entryID, text: "Teil", source: .keyboard))
        let entry = try XCTUnwrap(companion.history.first { $0.id == entryID })
        let link = DictationRecordings.entryURL(for: wav)
        let linkData = try Data(contentsOf: link)

        // Invalid UTF-8 that a lenient decode would turn into the right ID plus U+FFFD, an empty and a blank ID.
        for bad in [linkData + Data([0xFF]), Data(), Data("  \n".utf8)] {
            try bad.write(to: link)
            XCTAssertThrowsError(try recordings.removeKeptPartial(historyEntryID: entryID)) {
                XCTAssertEqual($0 as? DictationRecordings.StorageError, .unreadableEntryLink)
            }
            XCTAssertFalse(companion.deleteHistory(entry, recordings: recordings))
            XCTAssertTrue(companion.history.contains { $0.id == entryID })
            XCTAssertTrue(FileManager.default.fileExists(atPath: wav.path))
        }

        try linkData.write(to: link)
        XCTAssertTrue(companion.deleteHistory(entry, recordings: recordings))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wav.path))
    }

    // MARK: - Astra Final Check #3

    /// P0: every ID the Mac removed is barred on disk before any local case decides what happens here: also a meeting
    /// already deleted on this iPhone during the round, and one kept for its pending transcription.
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

    /// P0: `meetings-standard.json` is loaded only once the lock registry AND `meetings-removed-ids.json` are readable
    /// (only a missing file counts as empty): at launch (`reloadAll`) and when read again (`refreshLockRegistry`).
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

    /// P1: a `.entry` link holds exactly an ID `historyEntryID` makes (`kb-<job>`, `app-hex-dictation-<n>-<UUID>`,
    /// `app-keyboard-<job>`); anything else throws `unreadableEntryLink` and the Verlauf entry stays.
    func testEntryLinkWithMalformedIDKeepsTheVerlaufEntry() throws {
        let dir = try makeTempDir()
        let recordings = DictationRecordings(directory: dir.appendingPathComponent("Recordings", isDirectory: true),
                                             incompleteDirectory: dir.appendingPathComponent("IncompleteDictations", isDirectory: true))
        let incomplete = try recordings.resolvedIncompleteDirectory()
        try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
        let jobID = UUID().uuidString
        let wav = incomplete.appendingPathComponent("hex-dictation-5-\(UUID().uuidString).wav")
        try Data(repeating: 1, count: 64).write(to: wav)
        try recordings.begin(wav, startedAt: 0, keyboardJobID: jobID)
        let entryID = DictationRecordings.historyEntryID(for: wav, keyboardJobID: jobID)
        try recordings.release(wav, historyEntryID: entryID)
        let companion = try makeCompanion(in: dir)
        XCTAssertTrue(companion.recordDictation(id: entryID, text: "Teil", source: .keyboard))
        let entry = try XCTUnwrap(companion.history.first { $0.id == entryID })
        let link = DictationRecordings.entryURL(for: wav)
        let linkData = try Data(contentsOf: link)

        let malformed = ["kb-", "app-", "beliebiger Text", "kb-job 9", entryID + "\n", " " + entryID, "kb--", "kb-\u{FFFD}",
                         "app-hex-dictation-", "app-hex-dictation-x-A", "app-hex-dictation-5-", "app-hex-dictation-01-x",
                         "app-hex-dictation-01-\(UUID().uuidString)", "app-hex-dictation-5-x",
                         "app-hex-dictation-5-\(UUID().uuidString.lowercased())", "app-keyboard-", "app-other-1",
                         "KB-" + jobID, "kb-" + String(repeating: "a", count: 129)]
        for bad in malformed {
            try Data(bad.utf8).write(to: link)
            XCTAssertThrowsError(try recordings.removeKeptPartial(historyEntryID: entryID), bad) {
                XCTAssertEqual($0 as? DictationRecordings.StorageError, .unreadableEntryLink, bad)
            }
            XCTAssertFalse(companion.deleteHistory(entry, recordings: recordings), bad)
            XCTAssertTrue(companion.history.contains { $0.id == entryID }, bad)
            XCTAssertTrue(FileManager.default.fileExists(atPath: wav.path), bad)
        }

        // Every form a writer makes is accepted.
        let made = try recordings.makeURL(generation: 42)
        for valid in [entryID, DictationRecordings.historyEntryID(for: made, keyboardJobID: nil),
                      DictationRecordings.historyEntryID(for: URL(fileURLWithPath: "/x/keyboard-\(jobID)-\(UUID().uuidString).wav"), keyboardJobID: nil),
                      KeyboardInterruptedRecording.historyEntryID(jobID: "job-9")] {
            XCTAssertTrue(DictationRecordings.isValidEntryID(valid), valid)
        }
        // A handoff URL can only carry such a job ID.
        XCTAssertNotNil(KeyboardLaunchRequest(url: URL(string: "tell-dictation://keyboard/record?job=\(jobID)")!))
        XCTAssertNil(KeyboardLaunchRequest(url: URL(string: "tell-dictation://keyboard/record?job=a%20b")!))

        try linkData.write(to: link)
        XCTAssertTrue(companion.deleteHistory(entry, recordings: recordings))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wav.path))
        XCTAssertFalse(companion.history.contains { $0.id == entryID })
    }

    /// P1 (Check #4): a crash between writing locks and Mac-removed IDs is recovered atomically via
    /// `meetings-sync-tombstones-pending.json` before `reloadAll()` ever exposes `meetings-standard.json`.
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

    func testVerlaufDayTitlesMoveOnAtMidnight() async throws {
        let dir = try makeTempDir()
        let companion = try makeCompanion(in: dir)
        let today = Date()
        companion.now = { today }
        companion.history = [TellHistoryEntry(id: "e1", text: "Diktat", createdAt: today, source: .app)]
        XCTAssertEqual(companion.historyGroups.map(\.title), ["Heute"])
        companion.regroupHistoryIfDayChanged()
        XCTAssertEqual(companion.historyGroups.map(\.title), ["Heute"], "same day: nothing to do")

        let tomorrow = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: today))
        companion.now = { tomorrow }
        NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
        for _ in 0..<100 where companion.historyGroups.map(\.title) != ["Gestern"] {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(companion.historyGroups.map(\.title), ["Gestern"], "without waiting for a new dictation")
    }
}

// MARK: - Test doubles

/// A Keychain stand-in whose reads can fail like a locked Keychain.
private final class FakeSecureItem: TellSecureItem, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    private var failure: Error?
    private var writeCount = 0
    var data: Data? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    var readError: Error? {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }
    var writes: Int { lock.withLock { writeCount } }

    func read() throws -> Data? {
        try lock.withLock {
            if let failure { throw failure }
            return stored
        }
    }

    func write(_ data: Data?) throws {
        lock.withLock {
            writeCount += 1
            stored = data
        }
    }
}

private struct ThrowingEnricher: NoteEnricher {
    struct Failure: Error {}
    let name = "throwing"
    let endpoint: URL? = nil
    func enrich(note: MeetingNote, evidence: [TranscriptSegment], meeting: Meeting) async throws -> [EvidencedClaim] {
        throw Failure()
    }
}

private struct FailingHTTPClient: SyncHTTPClient {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.notConnectedToInternet)
    }
}

/// Thread-safe in-memory Tell Relay (`/v1/vault/<id>/blobs[/<name>]`) shared by the Mac and the iPhone.
private final class Build22RelayHTTPClient: SyncHTTPClient, @unchecked Sendable {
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

extension Build22HardeningAndSyncE2ETests {
    func testLocalRecordingReleasePreservesPermanentLocksAndSurvivesReload() throws {
        let dir = try makeTempDir()
        let store = try makeCompanion(in: dir)
        let meeting = TellMeeting(title: "Besprechung", start: Date(), isLocalOnly: true, localLabel: "Lokal")
        try store.meetingStore.recordLocalRecording(id: meeting.id)
        try store.commitMeeting(meeting)
        XCTAssertFalse(store.releaseRecoveredLock(id: meeting.id))
        XCTAssertTrue(store.releaseLocalRecording(id: meeting.id))
        let reopened = try makeCompanion(in: dir)
        reopened.reloadAll()
        XCTAssertFalse(try XCTUnwrap(reopened.meetings.first).isLocalOnly)
        for label in ["Lokal", "POINT", "Kunde"] {
            XCTAssertTrue(reopened.lockMeeting(id: meeting.id, label: label))
            XCTAssertFalse(reopened.releaseLocalRecording(id: meeting.id))
            XCTAssertFalse(reopened.releaseRecoveredLock(id: meeting.id))
            XCTAssertTrue(try XCTUnwrap(reopened.meetingsForSync()).isEmpty)
        }
    }

    func testGeneratedMeetingTitleOnlyReplacesItsOriginalPlaceholder() {
        let summary = TellMeetingSummary(points: [.init(text: "Die Übergabe am Montag vor dem Termin besprechen", timestamp: nil)])
        var meeting = TellMeeting(title: "Meeting 08:15", start: Date())
        meeting.applySuggestedTitle(from: summary)
        XCTAssertEqual(meeting.title, "Meeting 08:15")
        meeting.generatedTitle = meeting.title
        meeting.title = "Mein Titel"
        meeting.applySuggestedTitle(from: summary)
        XCTAssertEqual(meeting.title, "Mein Titel")
        meeting.title = "Meeting 08:15"
        meeting.applySuggestedTitle(from: summary)
        XCTAssertEqual(meeting.title, "Die Übergabe am Montag")
    }

    func testSearchRanksAcrossScopesAndHighlightsOriginalSpelling() {
        let old = Date(timeIntervalSince1970: 0)
        let body = TellHistoryEntry(text: "Erster Satz. Die Übergabe folgt morgen.", source: .keyboard)
        let note = TellMeeting(title: "Termin", start: .now, notes: ["Übergabe am Montag"])
        let title = TellMeeting(title: "Übergabe", start: old)
        let results = TellSearch.run("uebergabe", history: [body], meetings: [note, title], words: [], snippets: [])
        XCTAssertEqual(results.hits.map(\.rank), [0, 3, 4])
        XCTAssertEqual(results.hits.last?.before, "Die ")
        XCTAssertEqual(results.hits.last?.match, "Übergabe")
        XCTAssertEqual(results.hits.last?.after, " folgt morgen")
        XCTAssertEqual(TellSearch.normalize("Übergabe größer süß"), TellSearch.normalize("Uebergabe groesser suess"))
    }

    func testFeedbackPayloadContainsOnlyAllowedDiagnostics() throws {
        let diag = TellFeedbackDiagnostics(appVersion: "1.0.1 (26)", osVersion: "27.0", device: "iPhone",
                                          microphone: .denied, speechReady: true, syncConnected: false)
        XCTAssertEqual(diag.text, "Tell 1.0.1 (26)\niOS 27.0\nGerät: iPhone\nMikrofon: gesperrt\nSprachmodell: geladen\nGeräte-Sync: aus")
        for include in [false, true] {
            let payload = TellFeedbackPayload.make(kind: .idea, summary: " Idee ", details: "Beschreibung", contact: "",
                                                   includeDiagnostics: include, diagnostics: diag)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: payload.json()) as? [String: String])
            XCTAssertEqual(json, ["kind": "idea", "platform": "ios", "source": "app", "summary": "Idee",
                                  "details": "Beschreibung", "contact": "", "appVersion": include ? diag.appVersion : "",
                                  "osVersion": include ? diag.osVersion : "", "diagnostics": include ? diag.text : ""])
        }
    }
}

private struct FeedbackStub: FeedbackTransport {
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        XCTAssertEqual(request.url?.absoluteString, "https://feedback.usetell.app/v1/feedback")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.timeoutInterval, 15)
        return (Data(#"{"ok":true,"id":"fb-20261207081500-1234abcd"}"#.utf8), 201)
    }
}

extension Build22HardeningAndSyncE2ETests {
    func testFeedbackSubmissionValidatesInputAndShowsServerTicket() async {
        let model = FeedbackModel(diagnostics: .init(appVersion: "1", osVersion: "27", device: "iPhone",
                                                     microphone: .denied, speechReady: false, syncConnected: false),
                                  transport: FeedbackStub())
        model.summary = "abc"
        model.details = "12345678"
        XCTAssertFalse(model.canSend)
        model.summary = "abcd"
        model.details = "1234567 "
        XCTAssertFalse(model.canSend)
        model.details += "8"
        XCTAssertTrue(model.canSend)
        await model.submit()
        XCTAssertEqual(model.phase, .sent(id: "fb-20261207081500-1234abcd"))
    }
}
