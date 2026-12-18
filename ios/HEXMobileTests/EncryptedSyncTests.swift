import AVFAudio
import Foundation
import TellShared
import UIKit
import XCTest
@testable import Tell
final class EncryptedSyncTests: XCTestCase {
    func testLocalMeetingsArePhysicallySeparatedAndNeverEnterSyncSnapshot() throws {
        let dir = try makeTempDir()
        let meetingStore = TellMeetingStore(directory: dir)

        let standard = TellMeeting(
            id: "m-std",
            title: "Wochenplanung",
            start: Date(),
            duration: 1800,
            people: ["Sam"],
            isLocalOnly: false,
            notes: ["Release Build 13 prüfen"]
        )
        let point = TellMeeting(
            id: "m-point",
            title: "POINT Trainermeeting",
            start: Date(),
            duration: 2100,
            people: ["Team Nord"],
            isLocalOnly: true,
            localLabel: "POINT",
            notes: ["Vertrauliche Personaldaten"]
        )
        let kunde = TellMeeting(
            id: "m-kunde",
            title: "Kundengespräch",
            start: Date(),
            duration: 1200,
            isLocalOnly: true,
            localLabel: "Kunde",
            notes: ["Streng lokal"]
        )

        try meetingStore.saveAll([standard, point, kunde])
        XCTAssertEqual(meetingStore.loadStandardOnly().map(\.id), ["m-std"])
        XCTAssertEqual(Set(meetingStore.loadAll().map(\.id)), Set(["m-std", "m-point", "m-kunde"]))
        XCTAssertEqual(try meetingStore.loadRawStandardThrowing().map(\.id), ["m-std"])

        // Hard Sync Invariant Layer 1: TellSyncController.buildSyncSnapshot filters all Lokal meetings.
        let snapshot = TellSyncController.buildSyncSnapshot(
            glossary: TellGlossary(),
            snippets: TellSnippetBook(),
            meetings: [standard, point, kunde]
        )
        XCTAssertEqual(snapshot.notes.map(\.meetingID), ["m-std"])
        XCTAssertEqual(snapshot.meetings.map(\.id), ["m-std"])

        // Hard Sync Invariant Layer 2: even if forced into TellSync, SyncExport refuses POINT/Kunde.
        var replica = SyncReplica(device: "test-iphone")
        let forced = SyncSnapshot(
            notes: [
                SyncMeetingNote(id: "n-p", meetingID: "m-point", title: "POINT", text: "Geheim", profile: .point),
                SyncMeetingNote(id: "n-k", meetingID: "m-kunde", title: "Kunde", text: "Geheim", profile: .kunde),
                SyncMeetingNote(id: "n-s", meetingID: "m-std", title: "Standard", text: "OK", profile: .privat),
            ],
            meetings: [
                SyncMeeting(id: "m-point", title: "POINT", started: 1000, profile: .point),
                SyncMeeting(id: "m-kunde", title: "Kunde", started: 1001, profile: .kunde),
                SyncMeeting(id: "m-std", title: "Standard", started: 1002, profile: .privat),
            ]
        )
        let staged = SyncExport.stage(forced, into: &replica, includesMeetings: true)
        XCTAssertEqual(staged.refused, 4, "POINT and Kunde notes and meetings must be refused by TellSync")
        XCTAssertEqual(SyncExport.snapshot(of: replica).notes.map(\.meetingID), ["m-std"])
        XCTAssertEqual(SyncExport.snapshot(of: replica).meetings.map(\.id), ["m-std"])
    }

    @MainActor
    func testTellSyncSetupPairRotateAndE2EERelayConvergence() async throws {
        let dirA = try makeTempDir()
        let dirB = try makeTempDir()
        let suiteA = "tell.syncA.\(UUID().uuidString)"
        let suiteB = "tell.syncB.\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let syncA = TellSyncController(directory: dirA.appendingPathComponent("sync"), defaults: defaultsA)
        let syncB = TellSyncController(directory: dirB.appendingPathComponent("sync"), defaults: defaultsB)

        syncA.setupNewVault()
        XCTAssertTrue(syncA.isConnected)
        XCTAssertEqual(syncA.words.count, 12)

        // Invalid phrase fails checksum/count cleanly.
        XCTAssertFalse(syncB.preparePairing(from: "only three words"))
        XCTAssertNotNil(syncB.errorMessage)

        // QR/URI pairing with custom relay URL works end-to-end.
        syncA.relayURLString = "https://relay.example.com"
        let uri = try XCTUnwrap(syncA.pairingURI)
        XCTAssertTrue(uri.hasPrefix("tell-sync://v1/"))
        XCTAssertTrue(uri.contains("relay=https://relay.example.com"))
        XCTAssertTrue(syncB.preparePairing(from: uri))
        XCTAssertTrue(syncB.confirmPairing(expected: try XCTUnwrap(syncB.pendingPairing)))
        XCTAssertEqual(syncB.words, syncA.words)
        XCTAssertEqual(syncB.relayURLString, "https://relay.example.com")

        // Disable Bonjour for deterministic in-memory Relay test.
        syncA.bonjourEnabled = false
        syncB.bonjourEnabled = false

        let companionA = TellCompanionStore(
            historyStore: TellHistoryStore(directory: dirA, spool: TellDictationSpool(container: dirA)),
            meetingStore: TellMeetingStore(directory: dirA),
            glossaryStore: TellGlossaryStore(directory: dirA),
            snippetStore: TellSnippetStore(directory: dirA),
            sync: syncA
        )
        let companionB = TellCompanionStore(
            historyStore: TellHistoryStore(directory: dirB, spool: TellDictationSpool(container: dirB)),
            meetingStore: TellMeetingStore(directory: dirB),
            glossaryStore: TellGlossaryStore(directory: dirB),
            snippetStore: TellSnippetStore(directory: dirB),
            sync: syncB
        )

        _ = companionA.addTerm("TellSync")
        _ = companionA.setAlias(heard: "tel sink", written: "TellSync")
        _ = companionA.addSnippet(trigger: "mfg", text: "Mit freundlichen Grüßen")
        companionA.addMeeting(TellMeeting(id: "local-secret", title: "POINT Intern", start: Date(), duration: 600, isLocalOnly: true, localLabel: "POINT", notes: ["TOP SECRET"]))
        companionA.addMeeting(TellMeeting(id: "std-meeting", title: "Team Sync", start: Date(), duration: 600, isLocalOnly: false, notes: ["Öffentliche Notiz"]))

        let relayServer = RecordingRelay()
        await syncA.syncNow(companion: companionA, httpClient: relayServer, discoverSeconds: 0)
        await syncB.syncNow(companion: companionB, httpClient: relayServer, discoverSeconds: 0)

        // Verify zero plaintext leaked onto the relay wire (every blob is padded TSB1 ciphertext).
        let storedBlobs = relayServer.allBlobs()
        XCTAssertFalse(storedBlobs.isEmpty)
        for blob in storedBlobs {
            XCTAssertTrue(SyncEnvelope.hasSealedShape(blob), "Relay must only ever see padded TSB1 blobs")
            let raw = String(decoding: blob, as: UTF8.self)
            XCTAssertFalse(raw.contains("TOP SECRET"))
            XCTAssertFalse(raw.contains("TellSync"))
        }

        // Device B received Wörterbuch, Snippets & Standard meeting — NEVER the Lokal POINT meeting!
        XCTAssertTrue(companionB.glossary.terms.contains("TellSync"))
        XCTAssertEqual(companionB.glossary.aliases["tel sink"], "TellSync")
        XCTAssertEqual(companionB.snippets.snippets.first?.trigger, "mfg")
        XCTAssertTrue(companionB.meetings.contains(where: { $0.id == "std-meeting" }))
        XCTAssertFalse(companionB.meetings.contains(where: { $0.id == "local-secret" }))

        // Key rotation creates 12 new words and a new vault ID.
        let oldWords = syncA.words
        let oldPrefix = syncA.vaultIDPrefix
        await syncA.rotateKey(httpClient: relayServer)
        XCTAssertEqual(syncA.words.count, 12)
        XCTAssertNotEqual(syncA.words, oldWords)
        XCTAssertNotEqual(syncA.vaultIDPrefix, oldPrefix)
    }
}
