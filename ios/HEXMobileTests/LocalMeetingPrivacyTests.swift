import AVFAudio
import Foundation
import os
import TellShared
import XCTest
@testable import Tell

@MainActor
final class LocalMeetingPrivacyTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("tell-1.0-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeCompanion(summarizer: TellMeetingSummarizer? = nil) -> TellCompanionStore {
        let suite = "tell.release10.\(directory.lastPathComponent)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return TellCompanionStore(
            historyStore: TellHistoryStore(directory: directory, spool: TellDictationSpool(container: directory)),
            meetingStore: TellMeetingStore(directory: directory),
            glossaryStore: TellGlossaryStore(directory: directory),
            snippetStore: TellSnippetStore(directory: directory),
            sync: TellSyncController(directory: directory.appendingPathComponent("sync", isDirectory: true), defaults: defaults),
            makeSummarizer: summarizer.map { value in { value } }
        )
    }

    private func meeting(id: String, label: String?, notes: [String] = []) -> TellMeeting {
        TellMeeting(
            id: id,
            title: "Planung",
            start: Date(timeIntervalSince1970: 1_764_720_000),
            duration: 600,
            isLocalOnly: label != nil,
            localLabel: label,
            notes: notes,
            transcript: [
                TellTranscriptTurn(speaker: "Aufnahme", timestamp: "00:00", text: "Wir haben beschlossen, dass der neue Schichtplan für die Trainer ab Januar gilt. Das Budget für die Geräte liegt bei 4500 Euro."),
                TellTranscriptTurn(speaker: "Aufnahme", timestamp: "00:30", text: "Ich schicke den Entwurf für den Schichtplan am Freitag an das Team."),
                TellTranscriptTurn(speaker: "Aufnahme", timestamp: "05:00", text: "Die Umfrage unter den Mitgliedern zeigt großes Interesse an zusätzlichen Kursen am frühen Morgen."),
            ]
        )
    }

    func testClipboardRechecksLockEvenForAnAlreadyOpenMenu() throws {
        let first = makeCompanion()
        let standard = meeting(id: "clipboard", label: nil)
        first.addMeeting(standard)
        let turn = try XCTUnwrap(standard.transcript.first)
        XCTAssertEqual(first.clipboardText(meetingID: standard.id, turn: turn), turn.text)
        XCTAssertTrue(first.lockMeeting(id: standard.id, label: "POINT"))
        XCTAssertNil(first.clipboardText(meetingID: standard.id, turn: turn))
        XCTAssertNil(makeCompanion().clipboardText(meetingID: standard.id, turn: turn))
        XCTAssertNil(first.clipboardText(meetingID: "missing", turn: turn))
    }

    // MARK: - Local summary

    func testSummaryKeepsTheOriginalEvidenceForTypedNotes() async throws {
        let rent = "Die Miete beträgt nicht 400 Euro, sondern 350 Euro."
        let invoice = "Die Rechnung über 500 Euro ist noch nicht bezahlt."
        var source = meeting(id: "evidence", label: "POINT", notes: ["Miete", "Rechnung"])
        source.transcript = [
            TellTranscriptTurn(speaker: "Aufnahme", timestamp: "00:05", text: rent),
            TellTranscriptTurn(speaker: "Aufnahme", timestamp: "00:30", text: invoice),
            TellTranscriptTurn(speaker: "Aufnahme", timestamp: "00:45", text: "Nein, noch nicht.")
        ]
        let summary = try await TellMeetingSummarizer(enricher: ExtractiveEnricher()).summarize(source)
        XCTAssertEqual(summary.points, [.init(text: rent, timestamp: "00:05"), .init(text: invoice, timestamp: "00:30")])
        XCTAssertTrue(summary.decisions.isEmpty)
        XCTAssertTrue(summary.todos.isEmpty)
    }

    func testOfflineSummaryKeepsContrastsAsTimestampedFacts() async throws {
        let statements = [
            "Wir haben nicht das Budget beschlossen, sondern den Zeitplan.",
            "Ich kümmere mich nicht darum, sondern die Hausverwaltung.",
            "Ich schicke das Angebot nicht bis Freitag, sondern bis Montag."
        ]
        var source = meeting(id: "contrast", label: "Kunde", notes: ["Zeitplan", "Hausverwaltung", "Angebot"])
        source.transcript = statements.enumerated().map { index, text in
            TellTranscriptTurn(speaker: "Aufnahme", timestamp: "00:\((index + 1) * 10)", text: text)
        }
        let summary = try await TellMeetingSummarizer(enricher: FoundationModelsEnricher(generate: nil)).summarize(source)
        XCTAssertEqual(summary.points.map(\.text), statements)
        XCTAssertEqual(summary.points.compactMap(\.timestamp), ["00:10", "00:20", "00:30"])
        XCTAssertTrue(summary.decisions.isEmpty)
        XCTAssertTrue(summary.todos.isEmpty)
    }

    func testSummaryWorksForStandardAndLokalWithoutAnyNetworkRequest() async throws {
        RequestCounter.reset()
        XCTAssertTrue(URLProtocol.registerClass(RequestCounter.self))
        defer { URLProtocol.unregisterClass(RequestCounter.self) }

        for label in [nil, "POINT", "Kunde"] {
            let companion = makeCompanion()
            let id = "m-\(label ?? "standard")"
            companion.addMeeting(meeting(id: id, label: label))

            let worked = await companion.summarizeMeeting(id: id)
            XCTAssertTrue(worked, id)

            let saved = try XCTUnwrap(TellMeetingStore(directory: directory).loadAll().first { $0.id == id })
            let summary = try XCTUnwrap(saved.summary, id)
            XCTAssertFalse(summary.todos.isEmpty, "\(id): the commitment becomes an open item")
            XCTAssertFalse((summary.decisions + summary.points).isEmpty, id)
            XCTAssertEqual(saved.openItems, summary.todos.count)
            XCTAssertEqual(saved.isLocalOnly, label != nil)
        }
        XCTAssertEqual(RequestCounter.count, 0)
    }

    func testEnricherWithNetworkEndpointIsRefusedForEveryProfile() async {
        let enricher = NetworkedEnricher()
        for label in [nil, "POINT", "Kunde"] {
            do {
                _ = try await TellMeetingSummarizer(enricher: enricher).summarize(meeting(id: "m", label: label))
                XCTFail("A network enricher must never run (\(label ?? "Standard"))")
            } catch {
                XCTAssertTrue(error is HybridSynthesizer.Failure, "\(error)")
            }
        }
        XCTAssertEqual(enricher.calls.withLock { $0 }, 0)
    }

    func testInventedNumberNeverReachesTheSummary() async throws {
        let summary = try await TellMeetingSummarizer(enricher: InventingEnricher())
            .summarize(meeting(id: "m", label: "POINT", notes: ["Budget Geräte"]))
        let text = (summary.decisions + summary.todos + summary.points).map(\.text).joined(separator: "\n")
        XCTAssertFalse(text.contains("9900"), text)
    }

    func testSummaryStaysOutOfSyncAndGoesWhenTheTranscriptChanges() async throws {
        let companion = makeCompanion()
        companion.addMeeting(meeting(id: "m", label: nil))
        await companion.summarizeMeeting(id: "m")
        companion.meetings[0].summary?.points.append(.init(text: "NUR-AUF-DIESEM-IPHONE"))

        let snapshot = TellSyncController.buildSyncSnapshot(glossary: TellGlossary(), snippets: TellSnippetBook(), meetings: companion.meetings)
        XCTAssertEqual(snapshot.meetings.count, 1)
        XCTAssertFalse(String(describing: snapshot).contains("NUR-AUF-DIESEM-IPHONE"))

        companion.updateMeetingTranscript(id: "m", transcript: [TellTranscriptTurn(speaker: "Aufnahme", timestamp: "00:00", text: "Neuer Text.")])
        XCTAssertNil(companion.meetings[0].summary)
    }

    // MARK: - Locked launch

    func testLaunchOnLockedIPhoneKeepsEarlierLokalMeetings() throws {
        let store = TellMeetingStore(directory: directory)
        try store.saveAll([meeting(id: "old", label: "POINT", notes: ["Wichtig"])])
        // An unreadable file is what iOS data protection gives a process launched on a locked iPhone.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.localURL.path)
        XCTAssertThrowsError(try store.loadLocal())

        let companion = makeCompanion()
        companion.reloadAll()
        companion.addMeeting(meeting(id: "new", label: "POINT"))
        // Launch recovery rebuilds a bare entry from the audio of a meeting it cannot see.
        companion.addMeeting(TellMeeting(id: "old", title: "Meeting 14:00", start: Date(), isLocalOnly: true))

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.localURL.path)
        XCTAssertEqual(try store.loadLocal().map(\.id), ["old"], "The locked file must not be replaced")

        companion.restoreLockedMeetingsIfPossible()
        let saved = store.loadAll()
        XCTAssertEqual(Set(saved.map(\.id)), ["old", "new"])
        XCTAssertEqual(saved.first { $0.id == "old" }?.notes, ["Wichtig"])
    }

    func testMeetingLockedLaterStaysLokalOnLockedColdStartWithDuplicates() throws {
        let store = TellMeetingStore(directory: directory)
        var standard = meeting(id: "m-locked", label: nil, notes: ["Wichtig"])
        standard.audioDirectoryName = try makeRecording(id: "m-locked")
        let first = makeCompanion()
        first.addMeeting(standard)
        first.lockMeeting(id: "m-locked", label: "POINT")
        let folder = store.audioRoot.appendingPathComponent(try XCTUnwrap(standard.audioDirectoryName))
        XCTAssertEqual(TellAudioSpool.readManifest(in: folder)?.isLocalOnly, true)
        XCTAssertEqual(TellAudioSpool.readManifest(in: folder)?.localLabel, "POINT")

        // A second Lokal meeting only the encrypted file knows, and a stale Standard copy of the first.
        var other = meeting(id: "m-other", label: "Kunde", notes: ["Vertraulich"])
        other.audioDirectoryName = try makeRecording(id: "m-other")
        first.addMeeting(other)
        try store.saveAll([standard], keepingLocalFile: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.localURL.path)

        let companion = makeCompanion()
        companion.reloadAll()
        XCTAssertTrue(companion.hasLockedLocalMeetings)
        companion.meetings.append(standard)
        let recorder = makeRecorder(companion)
        XCTAssertEqual(recorder.cleanupOrphanedStateOnLaunch(), 0, "Unknown audio waits for the encrypted file")
        XCTAssertFalse(companion.meetings.contains { $0.id == "m-other" })
        XCTAssertEqual(TellMeetingStore.byID(companion.meetings)["m-locked"]?.localLabel, "POINT")
        XCTAssertTrue(store.loadStandardOnly().isEmpty, "The stale copy leaves the syncable file")

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.localURL.path)
        companion.restoreLockedMeetingsIfPossible()
        XCTAssertFalse(companion.hasLockedLocalMeetings)
        recorder.cleanupOrphanedStateOnLaunch()
        for meetings in [companion.meetings, store.loadAll()] {
            XCTAssertEqual(meetings.map(\.id).sorted(), ["m-locked", "m-other"])
            XCTAssertTrue(meetings.allSatisfy(\.isLocalOnly))
            XCTAssertEqual(meetings.first { $0.id == "m-locked" }?.localLabel, "POINT")
            XCTAssertEqual(meetings.first { $0.id == "m-locked" }?.notes, ["Wichtig"])
            XCTAssertEqual(meetings.first { $0.id == "m-other" }?.notes, ["Vertraulich"])
        }
    }

    func testDamagedLokalFileOnUnlockIsNeverReplaced() throws {
        let store = TellMeetingStore(directory: directory)
        try store.saveAll([meeting(id: "old", label: "POINT")])
        let intact = try Data(contentsOf: store.localURL)
        let damaged = Data(intact.dropLast(20))
        try damaged.write(to: store.localURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.localURL.path)
        let companion = makeCompanion()
        companion.reloadAll()

        // Unlocked: the file can be read again, but not decoded.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.localURL.path)
        companion.restoreLockedMeetingsIfPossible()
        companion.addMeeting(meeting(id: "new", label: "Kunde"))
        companion.addMeeting(meeting(id: "standard", label: nil))
        XCTAssertEqual(try Data(contentsOf: store.localURL), damaged)
        XCTAssertEqual(store.loadStandardOnly().map(\.id), ["standard"])

        let relaunched = makeCompanion()
        relaunched.reloadAll()
        XCTAssertEqual(relaunched.meetings.first { $0.id == "new" }?.localLabel, "Kunde", "New Lokal meetings survive a relaunch")
        XCTAssertEqual(try Data(contentsOf: store.localURL), damaged)

        try intact.write(to: store.localURL)
        relaunched.restoreLockedMeetingsIfPossible()
        XCTAssertEqual(try store.loadLocal().map(\.id).sorted(), ["new", "old"])
    }

    /// A crash between the `Lokal` and the `Standard` write leaves a stale `Standard` copy. Without a recording there is
    /// no manifest to say it is `Lokal`, so the lock registry has to, also while the iPhone is locked.
    func testLockRegistryKeepsAMeetingWithoutRecordingLokalOnLockedLaunch() throws {
        let store = TellMeetingStore(directory: directory)
        let standard = meeting(id: "m-silent", label: nil)
        let first = makeCompanion()
        first.addMeeting(standard)
        first.lockMeeting(id: "m-silent", label: "POINT")
        XCTAssertEqual(try store.loadLockedIDs(), ["m-silent": "POINT"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioRoot.path))

        try JSONEncoder.tell.encode([standard]).write(to: store.standardURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.localURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.localURL.path) }
        XCTAssertTrue(store.loadStandardOnly().isEmpty, "Never syncable again")

        let companion = makeCompanion()
        companion.reloadAll()
        XCTAssertEqual(companion.meetings.map(\.id), ["m-silent"])
        XCTAssertEqual(companion.meetings.first?.isLocalOnly, true)
        XCTAssertEqual(companion.meetings.first?.localLabel, "POINT")
    }

    func testFailedDeleteReportsItAndKeepsMeetingAndRecording() throws {
        let store = TellMeetingStore(directory: directory)
        let companion = makeCompanion()
        var value = meeting(id: "m-keep", label: nil)
        let name = try makeRecording(id: "m-keep")
        value.audioDirectoryName = name
        companion.addMeeting(value)

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        XCTAssertFalse(companion.deleteMeeting(id: "m-keep"))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        XCTAssertEqual(companion.meetings.map(\.id), ["m-keep"])
        XCTAssertEqual(store.loadStandardOnly().map(\.id), ["m-keep"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.audioRoot.appendingPathComponent(name).path))
        XCTAssertTrue(companion.deleteMeeting(id: "m-keep"), "Works once the files can be written again")
    }

    func testDamagedPendingLokalFileIsNeverOverwrittenOrRemoved() throws {
        let store = TellMeetingStore(directory: directory)
        try store.saveAll([meeting(id: "old", label: "POINT")])
        let damaged = Data("[{\"id\":\"only-here\"".utf8)
        try damaged.write(to: store.pendingLocalURL)
        XCTAssertThrowsError(try store.loadPendingLocal())

        let companion = makeCompanion()
        companion.reloadAll()
        companion.addMeeting(meeting(id: "new", label: "Kunde"))
        companion.addMeeting(meeting(id: "standard", label: nil))
        XCTAssertEqual(try Data(contentsOf: store.pendingLocalURL), damaged)
        XCTAssertEqual(try store.loadLocal().map(\.id).sorted(), ["new", "old"], "The readable file still takes meetings")
        XCTAssertFalse(companion.deleteMeeting(id: "old"), "An unread copy could bring it back")

        XCTAssertThrowsError(try store.saveAll([meeting(id: "lost", label: "POINT")], keepingLocalFile: true, keepingPendingFile: true))
        XCTAssertEqual(try Data(contentsOf: store.pendingLocalURL), damaged)
    }

    /// Nothing tells a Standard meeting from a locked one then: none is loaded, synced or lost.
    func testUnreadableLockRegistryKeepsEveryMeetingOnThisIPhone() async throws {
        let store = TellMeetingStore(directory: directory)
        let standard = meeting(id: "standard", label: nil)
        try store.saveAll([standard, meeting(id: "locked", label: "POINT")])
        let intact = try Data(contentsOf: store.lockedIDsURL)
        // A crash left a Standard copy of the locked meeting.
        try JSONEncoder.tell.encode([standard, meeting(id: "locked", label: nil)]).write(to: store.standardURL)
        try FileManager.default.removeItem(at: store.localURL)
        let damaged = Data("{\"locked\":".utf8)
        try damaged.write(to: store.lockedIDsURL)

        let companion = makeCompanion()
        companion.reloadAll()
        XCTAssertTrue(companion.meetings.isEmpty)
        XCTAssertNil(companion.meetingsForSync())
        XCTAssertTrue(store.loadStandardOnly().isEmpty)
        XCTAssertThrowsError(try companion.applySyncedData(
            glossary: companion.glossary.syncData, snippets: [],
            meetings: [syncMeeting("locked"), syncMeeting("other")], meetingNotes: [syncNote("locked")]
        ))
        XCTAssertTrue(companion.meetings.isEmpty)
        companion.sync.setupNewVault()
        companion.sync.relayEnabled = false
        companion.sync.bonjourEnabled = false
        await companion.sync.syncNow(companion: companion)
        XCTAssertNotNil(companion.sync.errorMessage)
        XCTAssertNil(companion.sync.lastSyncAt, "An empty export would delete the meetings on the other devices")

        // New meetings are saved beside what the file already holds.
        companion.addMeeting(meeting(id: "new", label: nil))
        companion.addMeeting(meeting(id: "new-local", label: "Kunde"))
        XCTAssertFalse(companion.deleteMeeting(id: "new"))
        XCTAssertEqual(Set(store.loadRawStandard().map(\.id)), ["standard", "locked", "new"])
        XCTAssertEqual(try store.loadLocal().map(\.id), ["new-local"])
        XCTAssertEqual(try Data(contentsOf: store.lockedIDsURL), damaged, "Never replaced")

        try intact.write(to: store.lockedIDsURL)
        companion.restoreLockedMeetingsIfPossible()
        XCTAssertEqual(Set(companion.meetingsForSync()?.map(\.id) ?? []), ["standard", "new"])
        XCTAssertEqual(companion.meetings.first { $0.id == "locked" }?.localLabel, "POINT")
        XCTAssertEqual(Set(try store.loadLockedIDs().keys), ["locked", "new-local"])
    }

    func testSyncNeverBringsBackALockedMeetingWhoseFileIsStillEncrypted() throws {
        let store = TellMeetingStore(directory: directory)
        try store.saveAll([meeting(id: "locked", label: "POINT")])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.localURL.path)
        let companion = makeCompanion()
        companion.reloadAll()
        XCTAssertTrue(companion.hasLockedLocalMeetings)

        try companion.applySyncedData(
            glossary: companion.glossary.syncData, snippets: [],
            meetings: [syncMeeting("locked"), syncMeeting("other")], meetingNotes: [syncNote("locked")]
        )
        XCTAssertEqual(companion.meetings.map(\.id), ["other"])
        XCTAssertEqual(store.loadRawStandard().map(\.id), ["other"])

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.localURL.path)
        companion.restoreLockedMeetingsIfPossible()
        XCTAssertEqual(companion.meetings.first { $0.id == "locked" }?.isLocalOnly, true)
    }

    private func syncMeeting(_ id: String) -> SyncMeeting {
        SyncMeeting(id: id, title: "Planung", started: 0, profile: .privat, segments: [], meta: nil)
    }

    private func syncNote(_ id: String) -> SyncMeetingNote {
        SyncMeetingNote(id: "note-\(id)", meetingID: id, title: "Planung", text: "Text", profile: .privat)
    }

    // MARK: - Meetings one after another

    func testAMeetingStillBeingSavedRefusesTheNextStartAndOthersCannotEndIt() async throws {
        let companion = makeCompanion()
        let disk = DispatchSemaphore(value: 0)
        let recorder = TellMeetingRecorder(
            audio: LocalMeetingAudio(), companion: companion, activity: LocalMeetingActivity(),
            recordingsRoot: companion.meetingStore.audioRoot, isWarmKeepaliveActive: { false }, isInBackground: { true },
            wavWriter: { samples, rate, url in
                disk.wait()
                try WavWriter.data(samples: samples, sampleRate: rate).write(to: url)
            }
        )
        XCTAssertNotNil(recorder.startMeeting())
        let id = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 100, count: 16_000))
        let stop = Task { await recorder.stopMeeting() }
        try await waitUntil { recorder.isStopping }

        XCTAssertNil(recorder.startMeeting())
        XCTAssertNotNil(recorder.lastError)
        recorder.finishStopping(meetingID: "m-other")
        recorder.disarmWarmBuffer()
        XCTAssertEqual(recorder.phase, .stopping(meetingID: id))
        XCTAssertEqual(recorder.cleanupOrphanedStateOnLaunch(), 0)

        disk.signal()
        let saved = await stop.value
        XCTAssertEqual(saved?.id, id)
        XCTAssertEqual(saved?.isPartial, false)
        XCTAssertEqual(recorder.phase, .idle)
        XCTAssertNotNil(recorder.startMeeting())
        recorder.finishStopping(meetingID: id)
        XCTAssertTrue(recorder.isRecording, "A late completion leaves the next meeting alone")
        await recorder.stopMeeting()
    }

    func testALateWriteFailureOfOneMeetingDoesNotHideTheNextOnes() async throws {
        let companion = makeCompanion()
        let diskIsFull = OSAllocatedUnfairLock(initialState: false)
        let recorder = TellMeetingRecorder(
            audio: LocalMeetingAudio(), companion: companion, activity: LocalMeetingActivity(),
            recordingsRoot: companion.meetingStore.audioRoot, chunkDurationSeconds: 1,
            isWarmKeepaliveActive: { false }, isInBackground: { true },
            wavWriter: { samples, rate, url in
                if diskIsFull.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
                try WavWriter.data(samples: samples, sampleRate: rate).write(to: url)
            }
        )
        XCTAssertNotNil(recorder.startMeeting())
        let first = try XCTUnwrap(recorder.activeMeetingID)
        await recorder.stopMeeting()
        XCTAssertNotNil(recorder.startMeeting())
        let second = try XCTUnwrap(recorder.activeMeetingID)

        recorder.simulateDelayedSpoolFailureForTesting(meetingID: first, error: CocoaError(.fileWriteOutOfSpace))
        await Task.yield()
        XCTAssertEqual(recorder.activeMeetingID, second)

        diskIsFull.withLock { $0 = true }
        recorder.ingestSamplesForTesting([Int16](repeating: 100, count: 16_000))
        try await waitUntil(seconds: 2) { companion.meetings.contains { $0.id == second } }

        XCTAssertEqual(companion.meetings.first { $0.id == second }?.isPartial, true)
    }

    // MARK: - Delete and transcript changes

    func testAPendingFileThatCannotBeRemovedFailsTheDelete() throws {
        let store = TellMeetingStore(directory: directory)
        let companion = makeCompanion()
        companion.addMeeting(meeting(id: "m-keep", label: "POINT"))
        companion.addMeeting(meeting(id: "standard", label: nil))
        try JSONEncoder.tell.encode([meeting(id: "m-keep", label: "POINT")]).write(to: store.pendingLocalURL)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: store.pendingLocalURL.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: store.pendingLocalURL.path) }

        XCTAssertFalse(companion.deleteMeeting(id: "m-keep"))
        XCTAssertEqual(Set(companion.meetings.map(\.id)), ["m-keep", "standard"])
        XCTAssertEqual(try store.loadLocal().map(\.id), ["m-keep"], "Disk and memory agree again")
        companion.addMeeting(meeting(id: "later", label: nil))
        XCTAssertEqual(Set(store.loadStandardOnly().map(\.id)), ["standard", "later"], "Other meetings are still saved")

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: store.pendingLocalURL.path)
        XCTAssertTrue(companion.deleteMeeting(id: "m-keep"))
        let relaunched = makeCompanion()
        relaunched.reloadAll()
        XCTAssertEqual(Set(relaunched.meetings.map(\.id)), ["standard", "later"])
    }

    func testDeletingAMeetingRemovesItsRecordingForGood() throws {
        let companion = makeCompanion()
        for label in [nil, "POINT"] {
            let id = "m-\(label ?? "standard")"
            var value = meeting(id: id, label: label)
            let name = try makeRecording(id: id)
            value.audioDirectoryName = name
            companion.addMeeting(value)
            XCTAssertTrue(companion.deleteMeeting(id: id))
            XCTAssertFalse(FileManager.default.fileExists(atPath: companion.meetingStore.audioRoot.appendingPathComponent(name).path))
        }

        // A sync round that began before the deletion still carries the meeting.
        try companion.applySyncedData(
            glossary: companion.glossary.syncData, snippets: [],
            meetings: [SyncMeeting(id: "m-standard", title: "Planung", started: 0, profile: .privat, segments: [], meta: nil)],
            meetingNotes: [SyncMeetingNote(id: "note-m-standard", meetingID: "m-standard", title: "Planung", text: "Text", profile: .privat)]
        )
        XCTAssertTrue(companion.meetings.isEmpty)

        let relaunched = makeCompanion()
        relaunched.reloadAll()
        XCTAssertEqual(makeRecorder(relaunched).cleanupOrphanedStateOnLaunch(), 0)
        XCTAssertTrue(relaunched.meetings.isEmpty)

        var odd = meeting(id: "odd", label: nil)
        odd.audioDirectoryName = ".."
        companion.addMeeting(odd)
        XCTAssertTrue(companion.deleteMeeting(id: "odd"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path), "Only a recording's own folder is ever removed")
    }

    func testChangedTurnClearsSummaryAndOpenItemsTogether() async {
        let companion = makeCompanion()
        let original = meeting(id: "m", label: nil).transcript
        func summarized() async {
            companion.addMeeting(meeting(id: "m", label: nil))
            await companion.summarizeMeeting(id: "m")
            XCTAssertGreaterThan(companion.meetings[0].openItems, 0)
        }

        await summarized()
        companion.updateMeetingTranscript(id: "m", transcript: original.map {
            TellTranscriptTurn(speaker: $0.speaker, timestamp: $0.timestamp, text: $0.text)
        })
        XCTAssertNotNil(companion.meetings[0].summary, "A new ID alone is no change")

        for change in [\TellTranscriptTurn.timestamp, \.speaker, \.text] {
            await summarized()
            var turns = original
            turns[1][keyPath: change] = "00:31"
            companion.updateMeetingTranscript(id: "m", transcript: turns)
            XCTAssertNil(companion.meetings[0].summary)
            XCTAssertEqual(companion.meetings[0].openItems, 0)
        }
    }

    func testAudioExpiresOnlyAfterDurableTranscriptionAndProfileDeadline() throws {
        let companion = makeCompanion()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for label in [nil, "POINT", "Kunde"] {
            let id = "retention-\(label ?? "standard")"
            var m = meeting(id: id, label: label)
            let name = try makeRecording(id: id)
            m.audioDirectoryName = name
            m.audioChunkCount = 1
            m.transcript[0].chunkID = "chunk-001"
            XCTAssertTrue(companion.addMeeting(m))
            let folder = companion.meetingStore.audioRoot.appendingPathComponent(name)
            var manifest = try XCTUnwrap(TellAudioSpool.readManifest(in: folder))
            let deadline = start.addingTimeInterval(label == "POINT" ? 7200 : 86400)
            let partial = folder.appendingPathComponent("segment-002.pcm.partial")
            var checkpoints = TellTranscriptCheckpoints()
            checkpoints.chunks["chunk-001.wav"] = .init(text: m.transcript[0].text, offsetSeconds: 0, sampleCount: 16_000)
            try checkpoints.save(in: folder)
            companion.expireTranscribedAudio(now: deadline)
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "legacy recording")
            manifest.audioRetentionStart = start
            try TellAudioSpool.writeManifest(manifest, in: folder)
            companion.expireTranscribedAudio(now: deadline.addingTimeInterval(-1))
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
            try Data([0, 1]).write(to: partial)
            companion.expireTranscribedAudio(now: deadline)
            XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
            try FileManager.default.removeItem(at: partial)
            checkpoints.chunks["chunk-001.wav"]?.text = "Anderer Text"
            try checkpoints.save(in: folder)
            companion.expireTranscribedAudio(now: deadline)
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
            checkpoints.chunks["chunk-001.wav"]?.text = m.transcript[0].text
            try checkpoints.save(in: folder)
            let call = TellAudioSpool.Manifest.GapRecord(atSeconds: 1, seconds: 30, reason: .interruption)
            for reason in [TellAudioSpool.Manifest.GapRecord.Reason.overflow, .stall] {
                manifest.gaps = [call, .init(atSeconds: 32, seconds: 1, reason: reason)]
                try TellAudioSpool.writeManifest(manifest, in: folder)
                companion.expireTranscribedAudio(now: deadline)
                XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
            }
            manifest.gaps = [call]
            try TellAudioSpool.writeManifest(manifest, in: folder)
            companion.expireTranscribedAudio(now: deadline)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
            let saved = try XCTUnwrap(TellMeetingStore(directory: directory).loadAll().first { $0.id == id })
            XCTAssertNil(saved.audioDirectoryName)
            XCTAssertEqual(saved.transcript, m.transcript)
            XCTAssertEqual(saved.isLocalOnly, label != nil)
        }
    }

    private func makeRecording(id: String) throws -> String {
        let name = "20261203-100000-\(id)"
        let folder = directory.appendingPathComponent("MeetingsAudio/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try WavWriter.data(samples: [Int16](repeating: 100, count: 16_000), sampleRate: 16_000, channels: 1)
            .write(to: folder.appendingPathComponent("chunk-001.wav"))
        try TellAudioSpool.writeManifest(
            TellAudioSpool.Manifest(
                meetingID: id, startedAt: Date(), isLocalOnly: false, localLabel: nil,
                state: .completed, sampleRate: 16_000, includedPreRollSeconds: 0
            ),
            in: folder
        )
        return name
    }

    private func makeRecorder(_ companion: TellCompanionStore) -> TellMeetingRecorder {
        TellMeetingRecorder(
            audio: LocalMeetingAudio(), companion: companion, activity: LocalMeetingActivity(),
            recordingsRoot: companion.meetingStore.audioRoot, isWarmKeepaliveActive: { false }, isInBackground: { true }
        )
    }

    func testCalendarNeverStartsARecordingAndPrefillOnlyNamesTheNextMeeting() async throws {
        var clock = Date(timeIntervalSince1970: 1_764_720_000)
        let audio = LocalMeetingAudio()
        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: makeCompanion(),
            activity: LocalMeetingActivity(),
            recordingsRoot: directory.appendingPathComponent("audio"),
            now: { clock },
            isWarmKeepaliveActive: { false },
            isInBackground: { true }
        )

        let monitor = TellCalendarMonitor(readAccess: { .undecided })
        monitor.refresh()
        XCTAssertNil(monitor.suggestion, "Without access nothing is read")

        recorder.prefill = TellMeetingPrefill(
            id: "1", title: "Jour fixe", people: ["Anna"], start: clock, end: clock.addingTimeInterval(1800)
        )
        XCTAssertFalse(recorder.isMeetingActive)
        XCTAssertEqual(audio.meetingStarts, 0)

        XCTAssertNotNil(recorder.startMeeting())
        clock.addTimeInterval(60)
        let stopped1 = await recorder.stopMeeting()
        let first = try XCTUnwrap(stopped1)
        XCTAssertEqual(first.title, "Jour fixe")
        XCTAssertEqual(first.people, ["Anna"])

        XCTAssertNotNil(recorder.startMeeting())
        let stopped2 = await recorder.stopMeeting()
        let second = try XCTUnwrap(stopped2)
        XCTAssertNotEqual(second.title, "Jour fixe")
        XCTAssertEqual(second.people, [])
    }

    // MARK: - Shipped bundle

    func testShippedPrivacyManifestsMatchTheAppStoreAnswers() throws {
        let plugIns = try XCTUnwrap(Bundle.main.builtInPlugInsURL)
        for bundle in [Bundle.main.bundleURL, plugIns.appendingPathComponent("TellWidgets.appex"), plugIns.appendingPathComponent("TellKeyboard.appex")] {
            let data = try Data(contentsOf: bundle.appendingPathComponent("PrivacyInfo.xcprivacy"))
            let manifest = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false, bundle.lastPathComponent)
            let collected = try XCTUnwrap(manifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
            // Only the app talks to Tell Relay.
            XCTAssertEqual(
                collected.compactMap { $0["NSPrivacyCollectedDataType"] as? String },
                bundle == Bundle.main.bundleURL ? ["NSPrivacyCollectedDataTypeUserID", "NSPrivacyCollectedDataTypeOtherDataTypes"] : [],
                bundle.lastPathComponent
            )
            for type in collected {
                XCTAssertEqual(type["NSPrivacyCollectedDataTypeLinked"] as? Bool, false)
                XCTAssertEqual(type["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
                XCTAssertEqual(type["NSPrivacyCollectedDataTypePurposes"] as? [String], ["NSPrivacyCollectedDataTypePurposeAppFunctionality"])
            }
            XCTAssertNotNil(manifest["NSPrivacyAccessedAPITypes"] as? [Any], bundle.lastPathComponent)
        }
    }

    func testLockingWhileRegistryIsUnreadablePersistsPendingMarkerAndBlocksSyncAfterRecovery() throws {
        let store = TellMeetingStore(directory: directory)
        let first = makeCompanion()
        first.addMeeting(meeting(id: "m-later-locked", label: nil))
        first.addMeeting(meeting(id: "m-other-local", label: "POINT"))
        let intactRegistry = try Data(contentsOf: store.lockedIDsURL)
        let damaged = Data("{broken".utf8)
        try damaged.write(to: store.lockedIDsURL)

        let duringDamage = makeCompanion()
        duringDamage.reloadAll()
        XCTAssertNil(duringDamage.meetingsForSync(), "Sync stays off while lock registry is unreadable")

        // Lock a meeting while the primary lock registry cannot be read: marker spills to pending file.
        duringDamage.addMeeting(meeting(id: "m-later-locked", label: "Kunde"))
        XCTAssertEqual(try Data(contentsOf: store.lockedIDsURL), damaged, "Damaged primary registry is never overwritten")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.pendingLockedIDsURL.path))

        // Recover primary registry, lock local file (encrypted cold launch), relaunch and receive sync for that ID.
        try intactRegistry.write(to: store.lockedIDsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.localURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.localURL.path) }

        let relaunched = makeCompanion()
        relaunched.reloadAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingLockedIDsURL.path), "Pending markers reconciled into primary registry")
        try relaunched.applySyncedData(
            glossary: relaunched.glossary.syncData,
            snippets: [],
            meetings: [SyncMeeting(id: "m-later-locked", title: "Geheim", started: 0, profile: .privat, segments: [], meta: nil)],
            meetingNotes: []
        )
        XCTAssertTrue(store.loadStandardOnly().isEmpty, "Previously locked meeting never re-enters Standard via sync")
        XCTAssertFalse(relaunched.meetings.contains { $0.id == "m-later-locked" && !$0.isLocalOnly })
    }
}

/// Counts every request `URLSession.shared` would send.
private final class RequestCounter: URLProtocol, @unchecked Sendable {
    private static let requests = OSAllocatedUnfairLock(initialState: 0)
    static var count: Int { requests.withLock { $0 } }
    static func reset() { requests.withLock { $0 = 0 } }

    override class func canInit(with request: URLRequest) -> Bool {
        requests.withLock { $0 += 1 }
        return false
    }
}

private struct NetworkedEnricher: NoteEnricher {
    let name = "cloud"
    let endpoint = URL(string: "https://api.anthropic.com/v1/messages")
    let calls = OSAllocatedUnfairLock(initialState: 0)

    func enrich(note: MeetingNote, evidence: [TranscriptSegment], meeting: Meeting) async throws -> [EvidencedClaim] {
        calls.withLock { $0 += 1 }
        return []
    }
}

/// Claims a number nobody said, with a real quote as its evidence.
private struct InventingEnricher: NoteEnricher {
    let name = "inventing"
    let endpoint: URL? = nil

    func enrich(note: MeetingNote, evidence: [TranscriptSegment], meeting: Meeting) async throws -> [EvidencedClaim] {
        evidence.map { EvidencedClaim(text: "Budget Geräte: 9900 Euro", kind: .fact, evidence: [Evidence(segment: $0, quote: $0.text)]) }
    }
}

@MainActor
private final class LocalMeetingAudio: AudioManaging {
    private(set) var meetingStarts = 0
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    func requestPermission() async -> Bool { true }
    func startKeepalive() throws {}
    func stopKeepalive() {}
    func deactivateSession() {}
    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        fatalError("unused")
    }
    func startMeetingTap(microphone: MicrophoneChoice, onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        meetingStarts += 1
    }
    func stopMeetingTap() {}
}

@MainActor
private final class LocalMeetingActivity: TellMeetingActivityManaging {
    let hasOrphanedLiveActivity = false
    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {}
    func endWarmReady() {}
    func startMeeting(meetingID: String, startedAt: Date, includedPreRollSeconds: Int, isLocalOnly: Bool, localLabel: String?) {}
    func updateMeeting(stage: TellMeetingActivityAttributes.Stage, startedAt: Date, pausedAt: Date?, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?, statusText: String) {}
    func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {}
    func endImmediately() {}
}
