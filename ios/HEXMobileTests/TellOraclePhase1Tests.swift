import AVFAudio
import Foundation
import os
import TellCore
import XCTest
@testable import Tell

/// Verifies every Oracle (GPT-6 Pro) Build-16 Phase-1 finding (P0.1–P0.5 + P1.1–P1.3):
/// - P0.1: Numbered `segment-NNN.pcm.partial` → `chunk-NNN.wav` prevents 30-s duplication on kill during rotation.
/// - P0.2: `manifest.json` written BEFORE first audio; crash recovery upserts exactly ONE `"unterbrochen, Audio gerettet"` entry preserving `Lokal · POINT`.
/// - P0.3: Zero `try?` swallowing; `pendingSamples` preserved on write failure; recorder stops & marks partial.
/// - P0.4: Process-wide `TellAudioSessionOwner` keyed by `captureID`; `fail()`/`endQuietly()` transition BEFORE release; real `web-closed` vs timeout cleanly separated.
/// - P0.5: `os_proc_available_memory() == 0` rejected on real devices (`allowUnboundedZero: false`) so Tell never loads into Jetsam.
/// - P1.1: Keyboard raw WAVs live in `KeyboardRecordings` (App Group) and are deleted only AFTER text is spooled.
/// - P1.2 & P1.3: Background-stopped meetings queue for foreground transcription; timestamps come from actual WAV sample counts; `stopMeeting(expectedMeetingID:)` is idempotent.
@MainActor
final class TellOraclePhase1Tests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() async throws {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        TellAudioSessionOwner.shared.reset()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-oracle-p1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeCompanionStore(in dir: URL) -> TellCompanionStore {
        TellCompanionStore(
            historyStore: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
            meetingStore: TellMeetingStore(directory: dir),
            glossaryStore: TellGlossaryStore(directory: dir),
            snippetStore: TellSnippetStore(directory: dir),
            sync: TellSyncController(directory: dir.appendingPathComponent("sync", isDirectory: true))
        )
    }

    // MARK: - P0.1: Numbered Segment Partials Prevent 30-s Duplication

    func testNumberedSegmentPartialDeduplicatesAgainstExistingChunkOnCrashDuringRotation() throws {
        let dir = try makeTempDir().appendingPathComponent("p01-dedup", isDirectory: true)
        let sampleRate = 16_000
        let spool = TellAudioSpool(
            directory: dir,
            chunkDurationSeconds: 1.0,
            sampleRate: sampleRate,
            manifest: TellAudioSpool.Manifest(meetingID: "m-p01", isLocalOnly: true, localLabel: "POINT")
        )
        try spool.start(preRoll: [])

        // Write 0.5 s into segment-001.pcm.partial
        let halfSec = [Int16](repeating: 321, count: sampleRate / 2)
        _ = try spool.append(halfSec)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: dir.appendingPathComponent("segment-001.pcm.partial").path),
            "Active partial must carry the exact segment number"
        )

        // Complete chunk-001.wav (1.0 s)
        let chunks = try spool.append(halfSec)
        XCTAssertEqual(chunks.map(\.lastPathComponent), ["chunk-001.wav"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("segment-001.pcm.partial").path))

        // Simulate abrupt kill right AFTER chunk-001.wav landed BEFORE segment-001.pcm.partial was deleted!
        let duplicatePartial = ([Int16](repeating: 321, count: sampleRate)).withUnsafeBytes { Data($0) }
        try duplicatePartial.write(to: dir.appendingPathComponent("segment-001.pcm.partial"))

        // Also leave 0.25 s in segment-002.pcm.partial (genuine unfinalized audio)
        let quarterSec = ([Int16](repeating: 654, count: sampleRate / 4)).withUnsafeBytes { Data($0) }
        try quarterSec.write(to: dir.appendingPathComponent("segment-002.pcm.partial"))

        let recovered = try TellAudioSpool.recover(in: dir, sampleRate: sampleRate)
        XCTAssertEqual(
            recovered.chunkURLs.map(\.lastPathComponent),
            ["chunk-001.wav", "chunk-002.wav"],
            "segment-001.pcm.partial must be dropped because chunk-001.wav already exists — 0 seconds duplicated!"
        )
        XCTAssertEqual(recovered.recoveredSamples, sampleRate + sampleRate / 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("segment-001.pcm.partial").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("segment-002.pcm.partial").path))
    }

    // MARK: - P0.2: Manifest Written Before First Audio & Idempotent Single-Entry Crash Recovery

    func testManifestWrittenBeforeAudioAndCrashRecoveryCreatesExactlyOneLocalPOINTMeeting() throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let crashedFolder = recordingsRoot.appendingPathComponent("20261203-000100-m-pointcrash", isDirectory: true)
        let sampleRate = 16_000

        let manifest = TellAudioSpool.Manifest(
            meetingID: "m-pointcrash",
            startedAt: Date(timeIntervalSince1970: 1_764_720_000),
            isLocalOnly: true,
            localLabel: "POINT",
            state: .recording,
            sampleRate: sampleRate,
            includedPreRollSeconds: 0
        )
        let spool = TellAudioSpool(
            directory: crashedFolder,
            chunkDurationSeconds: 10.0,
            sampleRate: sampleRate,
            manifest: manifest
        )
        // Before ANY audio is written, start() MUST already persist manifest.json with POINT lock!
        try spool.start(preRoll: [])
        let persisted = try XCTUnwrap(TellAudioSpool.readManifest(in: crashedFolder))
        XCTAssertEqual(persisted.meetingID, "m-pointcrash")
        XCTAssertTrue(persisted.isLocalOnly)
        XCTAssertEqual(persisted.localLabel, "POINT")
        XCTAssertEqual(persisted.state, .recording)

        // Append 3 s of audio and simulate crash (no finalize!)
        _ = try spool.append([Int16](repeating: 500, count: sampleRate * 3))

        let companion = makeCompanionStore(in: dir)
        let recorder = TellMeetingRecorder(
            audio: OracleFakeAudio(),
            companion: companion,
            activity: OracleFakeActivity(),
            recordingsRoot: recordingsRoot,
            isInBackground: { true }
        )

        let firstCount = recorder.cleanupOrphanedStateOnLaunch()
        XCTAssertEqual(firstCount, 1)
        XCTAssertEqual(companion.meetings.count, 1)
        let saved = try XCTUnwrap(companion.meetings.first)
        XCTAssertEqual(saved.id, "m-pointcrash")
        XCTAssertTrue(saved.isLocalOnly, "POINT privacy lock from manifest MUST survive crash recovery")
        XCTAssertEqual(saved.localLabel, "POINT")
        XCTAssertTrue(saved.isPartial)
        XCTAssertTrue(saved.needsTranscription)
        XCTAssertTrue(saved.notes.contains(where: { $0.contains("unterbrochen") && $0.contains("gerettet") }))

        // Second launch cleanup MUST be idempotent: 0 duplicates, still exactly 1 meeting!
        let secondCount = recorder.cleanupOrphanedStateOnLaunch()
        XCTAssertEqual(secondCount, 0)
        XCTAssertEqual(companion.meetings.count, 1)
        XCTAssertEqual(TellAudioSpool.readManifest(in: crashedFolder)?.state, .recovered)
    }

    // MARK: - P0.3: Pending Samples Preserved on Write Error & Partial Stop

    func testSpoolPreservesPendingSamplesOnErrorAndNeverSwallowsFailures() throws {
        let dir = try makeTempDir().appendingPathComponent("p03-error", isDirectory: true)
        let spool = TellAudioSpool(
            directory: dir,
            chunkDurationSeconds: 1.0,
            sampleRate: 16_000,
            maxBytes: 100_000,
            minFreeBytes: 500_000_000,
            freeSpaceProvider: { _ in 10_000_000 } // Simulate low disk space immediately
        )
        XCTAssertThrowsError(try spool.append([Int16](repeating: 1, count: 100)))
        XCTAssertEqual(spool.totalRecordedSamples, 0, "Failed append must not corrupt recorded sample count")
    }

    // MARK: - P0.4: Process-Wide TellAudioSessionOwner Keyed by captureID

    func testAudioSessionOwnerReleasesOnEarlyFailAndSeparatesWebCloseFromTimeout() throws {
        let owner = TellAudioSessionOwner()

        // 1. Early failure on capture c1 releases immediately without getting blocked by stale flags
        owner.beginCapture(captureID: "c1")
        XCTAssertTrue(owner.recordAudioState(captureID: "c1", otherAudio: true, interrupted: true))
        let earlyAction = owner.requestRelease(captureID: "c1", waitForWebClose: false, reason: "failed")
        XCTAssertEqual(earlyAction, .releaseNow(captureID: "c1", interrupted: true, playingAtStart: true, reason: "failed"))

        // 2. Normal stop waits for real WebKit close, then settles `TellAudio.resumeDelay` before releasing;
        // once web-closed arrives, the fallback timeout is a no-op
        owner.beginCapture(captureID: "c2")
        XCTAssertTrue(owner.recordAudioState(captureID: "c2", otherAudio: true, interrupted: true))
        let waitAction = owner.requestRelease(captureID: "c2", waitForWebClose: true, reason: "stopped")
        guard case .awaitWebClose(let waitedID, let token) = waitAction else {
            return XCTFail("Expected awaitWebClose, got \(waitAction)")
        }
        XCTAssertEqual(waitedID, "c2")
        let delayAction = owner.webAudioClosed(captureID: "c2")
        guard case .awaitResumeDelay(let delayedID, let delayToken) = delayAction else {
            return XCTFail("Expected awaitResumeDelay, got \(delayAction)")
        }
        XCTAssertEqual(delayedID, "c2")
        XCTAssertEqual(owner.fallbackTimeout(captureID: "c2", token: token), .none, "Timeout after real web-closed must be a no-op")
        XCTAssertEqual(
            owner.resumeDelayElapsed(captureID: "c2", token: delayToken),
            .releaseNow(captureID: "c2", interrupted: true, playingAtStart: true, reason: "web-closed")
        )
        XCTAssertEqual(owner.resumeDelayElapsed(captureID: "c2", token: delayToken), .none, "Second delay firing must be a no-op")

        // 3. Stale timeout or resume-delay from c3 NEVER releases newer capture c4 (and carries interrupted audio forward!)
        owner.beginCapture(captureID: "c3")
        owner.recordAudioState(captureID: "c3", otherAudio: true, interrupted: true)
        let wait3 = owner.requestRelease(captureID: "c3", waitForWebClose: true, reason: "stopped")
        guard case .awaitWebClose(_, let token3) = wait3 else { return XCTFail() }
        let delay3 = owner.webAudioClosed(captureID: "c3")
        guard case .awaitResumeDelay(_, let delayToken3) = delay3 else { return XCTFail() }

        owner.beginCapture(captureID: "c4")
        XCTAssertEqual(owner.fallbackTimeout(captureID: "c3", token: token3), .none, "Old capture timeout must NEVER touch newer capture")
        XCTAssertEqual(owner.resumeDelayElapsed(captureID: "c3", token: delayToken3), .none, "Old resume delay must NEVER touch newer capture")
        XCTAssertEqual(owner.webAudioClosed(captureID: "c3"), .none, "Old capture close must NEVER touch newer capture")
        XCTAssertEqual(
            owner.requestRelease(captureID: "c4", waitForWebClose: false, reason: "c4-done"),
            .releaseNow(captureID: "c4", interrupted: true, playingAtStart: true, reason: "c4-done"),
            "Carried interrupted-audio state must still resume music when c4 finishes"
        )
    }

    // MARK: - P0.5: os_proc_available_memory() == 0 Jetsam Guard

    func testZeroAvailableMemoryIsRejectedOnRealDeviceAndOnlyAllowedOnSimulator() {
        XCTAssertFalse(
            KeyboardParakeetBudget.allowsLoad(footprint: 50 << 20, available: 0, allowUnboundedZero: false),
            "available == 0 on a real iPhone means AT/OVER Jetsam limit!"
        )
        XCTAssertFalse(
            KeyboardParakeetBudget.allowsTranscription(footprint: 50 << 20, available: 0, audioSeconds: 5, allowUnboundedZero: false)
        )
        XCTAssertFalse(ParakeetTranscriber.hasRoomToLoad(available: 0, allowUnboundedZero: false))
        XCTAssertFalse(ParakeetUltraTranscriber.hasRoomToLoad(available: 0, allowUnboundedZero: false))
        XCTAssertNil(
            ParakeetUltraTranscriber.chosenLanguage(language: "de-DE", availableMemory: 0, setAside: false, checkingMemory: true, allowUnboundedZero: false)
        )
        // Download checks explicitly pass checkingMemory: false so downloads still work!
        XCTAssertEqual(
            ParakeetUltraTranscriber.chosenLanguage(language: "de-DE", availableMemory: 0, setAside: false, checkingMemory: false, allowUnboundedZero: false),
            "de-DE"
        )
        // Simulator keeps unbounded zero working cleanly
        XCTAssertTrue(KeyboardParakeetBudget.allowsLoad(footprint: 50 << 20, available: 0, allowUnboundedZero: true))
        XCTAssertTrue(ParakeetTranscriber.hasRoomToLoad(available: 0, allowUnboundedZero: true))
    }

    // MARK: - P1.1: Keyboard Raw WAV Saved in App Group KeyboardRecordings

    func testKeyboardRecordingURLUsesPersistentKeyboardRecordingsDirectory() throws {
        let url = KeyboardInterruptedRecording.recordingURL(for: "job-test-123")
        XCTAssertEqual(url.lastPathComponent, "keyboard-job-test-123.wav")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "KeyboardRecordings")
        let excluded = try url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(excluded, true)
    }

    // MARK: - P1.2 & P1.3: Deferred Foreground Transcription, Sample-Count Timestamps & Idempotent Stop

    func testBackgroundStopQueuesForegroundTranscriptionWithExactSampleCountTimestampsAndIdempotentStop() async throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let companion = makeCompanionStore(in: dir)
        let audio = OracleFakeAudio()
        let activity = OracleFakeActivity()
        var inBackground = true

        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: companion,
            activity: activity,
            recordingsRoot: recordingsRoot,
            chunkDurationSeconds: 12.0,
            isInBackground: { inBackground },
            transcribeChunk: { url in
                "Text für \(url.lastPathComponent)"
            }
        )

        XCTAssertEqual(recorder.startMeeting(), .directMoveColdStart)
        let firstID = try XCTUnwrap(recorder.activeMeetingID)

        // Chunk 1 = 12 s (full chunk), Chunk 2 = 7 s (partial chunk on stop)
        recorder.ingestSamplesForTesting([Int16](repeating: 100, count: 16_000 * 12))
        recorder.ingestSamplesForTesting([Int16](repeating: 200, count: 16_000 * 7))

        // Stop while locked/background: saved with needsTranscription == true, 0 background CoreML calls!
        let stopped1 = await recorder.stopMeeting(expectedMeetingID: firstID)
        let saved = try XCTUnwrap(stopped1)
        XCTAssertEqual(saved.id, firstID)
        XCTAssertTrue(saved.needsTranscription)
        XCTAssertTrue(saved.transcript.isEmpty)

        // P1.3 Idempotent stop: calling stopMeeting(expectedMeetingID: firstID) a second time returns nil & does NOT duplicate!
        let again = await recorder.stopMeeting(expectedMeetingID: firstID)
        XCTAssertNil(again)
        XCTAssertEqual(companion.meetings.count, 1)

        // Foreground arrives: resumePendingTranscriptionsIfPossible transcribes with EXACT sample-count timestamps (00:00, 00:12)!
        inBackground = false
        recorder.resumePendingTranscriptionsIfPossible()
        try await Task.sleep(for: .milliseconds(150))

        let updated = try XCTUnwrap(companion.meetings.first(where: { $0.id == firstID }))
        XCTAssertFalse(updated.needsTranscription, "Foreground transcription must clear needsTranscription")
        XCTAssertEqual(updated.transcript.count, 2)
        XCTAssertEqual(updated.transcript[0].timestamp, "00:00")
        XCTAssertEqual(updated.transcript[1].timestamp, "00:12", "Timestamp must come from actual WAV sample count (12 s), NOT fixed 30 s!")
    }

    // MARK: - D-021 Route B: Apple SpeechAnalyzer Default + Single ≥ 8 GB Upgrade Toggle

    func testRouteBDefaultsToAppleSpeechAnalyzerAndRestrictsPreciseDenglischTo8GBOrMore() throws {
        let suite = "tell.routeb.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Fresh install defaults to Apple SpeechAnalyzer (0 MB download, 0 keyboard RAM!)
        XCTAssertFalse(KeyboardParakeetSettings(defaults: defaults).isEnabled)
        XCTAssertFalse(MultilingualParakeetSettings(defaults: defaults).isEnabled)
        let freshPlan = KeyboardParakeetPlan.current(
            defaults: defaults,
            preferred: ["de-DE"],
            physicalMemory: 8 << 30,
            v2Downloaded: false,
            ultraDownloaded: false
        )
        XCTAssertEqual(freshPlan, .off, "Fresh install must start on instant Apple SpeechAnalyzer, never a download wall")
        XCTAssertNil(freshPlan.modelChoice)

        // 2. 4 GB and 6 GB iPhones (report ~3.7 GB / ~5.5 GB) NEVER enable the Parakeet Ultra upgrade
        XCTAssertFalse(MultilingualParakeetSettings.fits(physicalMemory: 4 << 30))
        XCTAssertFalse(MultilingualParakeetSettings.fits(physicalMemory: 6_000_000_000))
        XCTAssertFalse(KeyboardParakeetSettings.fits(physicalMemory: 6_000_000_000))

        // 3. ≥ 8 GB iPhones (~7.5 GB reported) support the single "Präzise · Denglisch" upgrade
        XCTAssertTrue(MultilingualParakeetSettings.fits(physicalMemory: 7_500 << 20))
        XCTAssertTrue(KeyboardParakeetSettings.fits(physicalMemory: 8 << 30))

        // 4. Turning on "Präzise · Denglisch" activates Ultra when downloaded, else falls back to Apple SpeechAnalyzer
        MultilingualParakeetSettings(defaults: defaults).isEnabled = true
        KeyboardParakeetSettings(defaults: defaults).isEnabled = true
        let downloadingPlan = KeyboardParakeetPlan.current(
            defaults: defaults,
            preferred: ["de-DE"],
            physicalMemory: 8 << 30,
            v2Downloaded: false,
            ultraDownloaded: false
        )
        XCTAssertNil(downloadingPlan.modelChoice, "While Ultra downloads, keyboard falls back seamlessly to Apple SpeechAnalyzer")

        let readyPlan = KeyboardParakeetPlan.current(
            defaults: defaults,
            preferred: ["de-DE"],
            physicalMemory: 8 << 30,
            v2Downloaded: false,
            ultraDownloaded: true
        )
        XCTAssertEqual(readyPlan.modelChoice?.model, .parakeetUltra)
        XCTAssertEqual(readyPlan.modelChoice?.language, "de-DE")
    }

    // MARK: - 2nd Oracle Audit P0.1: Crash Between Manifest Write (.recovered/.completed/.partial) and addMeeting

    func testAudit2_P01_CrashBetweenManifestWriteAndAddMeetingStillRecoversAndPreservesEdits() throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let sampleRate = 16_000

        for state in [TellAudioSpool.Manifest.State.recovered, .completed, .partial] {
            let meetingID = "m-orphan-\(state.rawValue)"
            let folder = recordingsRoot.appendingPathComponent("20261203-010000-\(meetingID)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let samples = [Int16](repeating: 444, count: sampleRate * 2)
            try WavWriter.data(samples: samples, sampleRate: sampleRate, channels: 1)
                .write(to: folder.appendingPathComponent("chunk-001.wav"), options: .atomic)
            let manifest = TellAudioSpool.Manifest(
                meetingID: meetingID,
                startedAt: Date(timeIntervalSince1970: 1_764_720_000),
                isLocalOnly: false,
                localLabel: nil,
                state: state,
                sampleRate: sampleRate,
                includedPreRollSeconds: 0,
                segments: [.init(index: 0, filename: "chunk-001.wav", sampleCount: samples.count)],
                needsTranscription: true
            )
            try TellAudioSpool.writeManifest(manifest, in: folder)
        }

        // Fresh store & recorder (simulating crash right after manifest write, BEFORE companion.addMeeting!)
        let companion = makeCompanionStore(in: dir)
        let recorder = TellMeetingRecorder(
            audio: OracleFakeAudio(),
            companion: companion,
            activity: OracleFakeActivity(),
            recordingsRoot: recordingsRoot,
            isInBackground: { true }
        )

        let recoveredCount = recorder.cleanupOrphanedStateOnLaunch()
        XCTAssertEqual(recoveredCount, 3, "Every .recovered/.completed/.partial folder missing from store must be rescued")
        XCTAssertEqual(companion.meetings.count, 3)

        // Edit one meeting's title & notes, then simulate a second launch: edits MUST survive!
        var edited = try XCTUnwrap(companion.meetings.first(where: { $0.id == "m-orphan-recovered" }))
        edited.title = "Wichtiges Kundengespräch"
        edited.notes = ["Eigene Notiz"]
        companion.addMeeting(edited)

        XCTAssertEqual(recorder.cleanupOrphanedStateOnLaunch(), 0, "Known meetings without partials must not re-recover")
        let after = try XCTUnwrap(companion.meetings.first(where: { $0.id == "m-orphan-recovered" }))
        XCTAssertEqual(after.title, "Wichtiges Kundengespräch")
        XCTAssertEqual(after.notes, ["Eigene Notiz"])
    }

    // MARK: - 2nd Oracle Audit P0.2: Legacy / Corrupted Manifest Fails Closed to Local-Only

    func testAudit2_P02_MissingOrCorruptedManifestFailsClosedToLocalOnlyAndNeverSyncs() throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let sampleRate = 16_000

        // 1. Legacy Build-16 folder with inflight.pcm and NO manifest.json
        let legacyFolder = recordingsRoot.appendingPathComponent("20261202-161000-m-legacy16", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyFolder, withIntermediateDirectories: true)
        let pcm = ([Int16](repeating: 777, count: sampleRate * 2)).withUnsafeBytes { Data($0) }
        try pcm.write(to: legacyFolder.appendingPathComponent("inflight.pcm"))

        // 2. Folder with corrupted / unreadable manifest.json
        let corruptFolder = recordingsRoot.appendingPathComponent("20261202-162000-m-corrupt16", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptFolder, withIntermediateDirectories: true)
        try Data("not-valid-json{{{".utf8).write(to: corruptFolder.appendingPathComponent("manifest.json"))
        try pcm.write(to: corruptFolder.appendingPathComponent("segment-001.pcm.partial"))

        let companion = makeCompanionStore(in: dir)
        let recorder = TellMeetingRecorder(
            audio: OracleFakeAudio(),
            companion: companion,
            activity: OracleFakeActivity(),
            recordingsRoot: recordingsRoot,
            isInBackground: { true }
        )

        XCTAssertEqual(recorder.cleanupOrphanedStateOnLaunch(), 2)
        for id in ["m-legacy16", "m-corrupt16"] {
            let m = try XCTUnwrap(companion.meetings.first(where: { $0.id == id }))
            XCTAssertTrue(m.isLocalOnly, "\(id) MUST fail closed to local-only when manifest is missing/corrupted")
            XCTAssertEqual(m.localLabel, TellAudioSpool.recoveredLocalFallbackLabel)
            XCTAssertNotEqual(m.localLabel, "POINT", "Must not fabricate POINT when metadata was lost")
        }

        // Verify sync snapshot strictly excludes both recovered local-only meetings!
        let snapshot = TellSyncController.buildSyncSnapshot(
            glossary: companion.glossary,
            snippets: companion.snippets,
            meetings: companion.meetings
        )
        XCTAssertTrue(snapshot.meetings.isEmpty, "Recovered local-only meetings must NEVER enter sync transports")
    }

    // MARK: - 2nd Oracle Audit P0.3: Transient Chunk-Write Failure Keeps Samples + Finalize Error + Unreadable Partial

    func testAudit2_P03_TransientChunkWriteFailurePreservesAllSamplesAndContent() throws {
        let dir = try makeTempDir().appendingPathComponent("p03-transient", isDirectory: true)
        let sampleRate = 16_000
        let firstPart = (0..<12_000).map { Int16(($0 % 300) + 1) } // 0.75 s
        let secondPart = (0..<8_000).map { Int16(($0 % 300) + 1001) } // 0.50 s -> crosses 1.0 s chunk boundary
        let expected = firstPart + secondPart

        let failNextWrite = OSAllocatedUnfairLock(initialState: true)
        let spool = TellAudioSpool(
            directory: dir,
            chunkDurationSeconds: 1.0,
            sampleRate: sampleRate,
            manifest: TellAudioSpool.Manifest(meetingID: "m-p03-transient"),
            wavWriter: { samples, rate, url in
                let shouldFail = failNextWrite.withLock { flag -> Bool in
                    if flag {
                        flag = false
                        return true
                    }
                    return false
                }
                if shouldFail {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try WavWriter.data(samples: samples, sampleRate: rate, channels: 1).write(to: url, options: .atomic)
            }
        )

        try spool.start(preRoll: [])
        _ = try spool.append(firstPart)
        // Second append triggers chunk rotation which transiently fails!
        XCTAssertThrowsError(try spool.append(secondPart))
        // Now finalize succeeds and MUST salvage ALL 20,000 samples (both firstPart and secondPart) with exact content!
        let summary = try spool.finalize(finalState: .partial, needsTranscription: true)
        XCTAssertEqual(summary.totalSamples, expected.count, "Transient chunk write failure must drop ZERO samples")

        var readBack: [Int16] = []
        for url in summary.chunkURLs {
            let data = try Data(contentsOf: url)
            XCTAssertGreaterThan(data.count, 44)
            let pcm = data.dropFirst(44)
            let count = pcm.count / 2
            var buf = [Int16](repeating: 0, count: count)
            _ = buf.withUnsafeMutableBytes { pcm.copyBytes(to: $0, count: count * 2) }
            readBack.append(contentsOf: buf)
        }
        XCTAssertEqual(readBack, expected, "Exact PCM sample content must match 1:1 after salvage finalize")
    }

    func testAudit2_P03_FinalizeWriteFailureMarksPartialAndPreservesAudioDirectoryAndUnreadablePartialSurvivesRecover() async throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let companion = makeCompanionStore(in: dir)
        let recorder = TellMeetingRecorder(
            audio: OracleFakeAudio(),
            companion: companion,
            activity: OracleFakeActivity(),
            recordingsRoot: recordingsRoot,
            chunkDurationSeconds: 30.0,
            isInBackground: { true },
            wavWriter: { _, _, _ in
                throw CocoaError(.fileWriteOutOfSpace)
            }
        )

        XCTAssertEqual(recorder.startMeeting(), .directMoveColdStart)
        recorder.ingestSamplesForTesting([Int16](repeating: 123, count: 16_000)) // Written to segment-001.pcm.partial
        let stopped2 = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped2)
        XCTAssertTrue(saved.isPartial, "Finalize WAV failure must mark meeting isPartial = true")
        XCTAssertNotNil(saved.audioDirectoryName, "Meeting must keep audioDirectoryName so on-disk partial stays reachable")

        // Unreadable partial during recover(): place a directory where segment-001.pcm.partial lives so Data(contentsOf:) throws
        let unreadableDir = dir.appendingPathComponent("unreadable-test", isDirectory: true)
        let fakePartial = unreadableDir.appendingPathComponent("segment-001.pcm.partial", isDirectory: true)
        try FileManager.default.createDirectory(at: fakePartial, withIntermediateDirectories: true)
        let rec = try TellAudioSpool.recover(in: unreadableDir, sampleRate: 16_000)
        XCTAssertTrue(rec.hadReadError, "Unreadable partial must report hadReadError = true")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fakePartial.path), "Unreadable partial must NEVER be deleted")
    }

    // MARK: - 2nd Oracle Audit P1.1: Route B Upgrade Normalization Across All 4 Legacy Combinations

    func testAudit2_P11_RouteBNormalizesAllFourLegacyCombinationsAcrossLanguagesAndCachedFiles() {
        let combos: [(ultra: Bool, kbd: Bool, ram: UInt64, expectedOn: Bool)] = [
            (false, false, 8 << 30, false),
            (false, true,  8 << 30, false),
            (true,  false, 8 << 30, false),
            (true,  true,  8 << 30, true),
            (true,  true,  6_000_000_000, false),
        ]
        for (idx, combo) in combos.enumerated() {
            let suite = "tell.p11.combo.\(idx).\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }

            defaults.set(combo.ultra, forKey: MultilingualParakeetSettings.enabledKey)
            defaults.set(combo.kbd, forKey: KeyboardParakeetSettings.enabledKey)

            let effective = KeyboardParakeetSettings.normalizeRouteBIfNeeded(defaults: defaults, physicalMemory: combo.ram)
            XCTAssertEqual(effective, combo.expectedOn, "Combo \(combo) effective mismatch")
            XCTAssertEqual(MultilingualParakeetSettings(defaults: defaults).isEnabled, combo.expectedOn)
            XCTAssertEqual(KeyboardParakeetSettings(defaults: defaults).isEnabled, combo.expectedOn)

            for lang in ["de-DE", "en-US"] {
                let plan = KeyboardParakeetPlan.current(
                    defaults: defaults,
                    preferred: [lang],
                    physicalMemory: combo.ram,
                    v2Downloaded: true,
                    ultraDownloaded: true
                )
                if combo.expectedOn {
                    XCTAssertEqual(plan.modelChoice?.model, .parakeetUltra)
                } else {
                    XCTAssertEqual(plan, .off, "Cached V2/Ultra files must NEVER override Route B OFF (\(lang))")
                    XCTAssertNil(plan.modelChoice)
                }
            }
        }

        // Verify ON -> OFF -> ON cycle cleanly toggles both keys together
        let suite = "tell.p11.cycle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        KeyboardParakeetSettings.setPreciseDenglisch(true, defaults: defaults)
        XCTAssertTrue(KeyboardParakeetSettings.isPreciseDenglischEnabled(defaults: defaults, physicalMemory: 8 << 30))
        KeyboardParakeetSettings.setPreciseDenglisch(false, defaults: defaults)
        XCTAssertFalse(KeyboardParakeetSettings.isPreciseDenglischEnabled(defaults: defaults, physicalMemory: 8 << 30))
        KeyboardParakeetSettings.setPreciseDenglisch(true, defaults: defaults)
        XCTAssertTrue(KeyboardParakeetSettings.isPreciseDenglischEnabled(defaults: defaults, physicalMemory: 8 << 30))
    }

    // MARK: - 2nd Oracle Audit P1.3: Delayed Spool Failure from Meeting A Must NEVER Stop Meeting B

    func testAudit2_P13_DelayedSpoolFailureFromMeetingANeverStopsMeetingB() async throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let companion = makeCompanionStore(in: dir)
        let recorder = TellMeetingRecorder(
            audio: OracleFakeAudio(),
            companion: companion,
            activity: OracleFakeActivity(),
            recordingsRoot: recordingsRoot,
            isInBackground: { true }
        )

        XCTAssertEqual(recorder.startMeeting(), .directMoveColdStart)
        let meetingA = try XCTUnwrap(recorder.activeMeetingID)
        _ = await recorder.stopMeeting(expectedMeetingID: meetingA)

        XCTAssertEqual(recorder.startMeeting(), .directMoveColdStart)
        let meetingB = try XCTUnwrap(recorder.activeMeetingID)
        XCTAssertNotEqual(meetingA, meetingB)

        // Deliver a late spool failure tagged with meeting A while meeting B is recording!
        recorder.simulateDelayedSpoolFailureForTesting(meetingID: meetingA, error: CocoaError(.fileWriteOutOfSpace))
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertTrue(recorder.isRecording, "Delayed failure from A must NOT stop active meeting B")
        XCTAssertEqual(recorder.activeMeetingID, meetingB)
        _ = await recorder.stopMeeting(expectedMeetingID: meetingB)
    }

    // MARK: - 2nd Oracle Audit P1.4: Foreground Stop Sets needsTranscription = true & Partial Chunk Failure Keeps It True

    func testAudit2_P14_ForegroundStopPersistsNeedsTranscriptionAndPartialChunkFailureKeepsItPending() async throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let companion = makeCompanionStore(in: dir)

        let recorder = TellMeetingRecorder(
            audio: OracleFakeAudio(),
            companion: companion,
            activity: OracleFakeActivity(),
            recordingsRoot: recordingsRoot,
            chunkDurationSeconds: 2.0,
            isInBackground: { false }, // Foreground!
            transcribeChunk: { url in
                try? await Task.sleep(for: .milliseconds(40))
                if url.lastPathComponent == "chunk-001.wav" {
                    return "Erster Chunk"
                }
                return nil // Simulate failure on chunk-002.wav!
            }
        )

        XCTAssertEqual(recorder.startMeeting(), .directMoveColdStart)
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 100, count: 16_000 * 2))
        recorder.ingestSamplesForTesting([Int16](repeating: 200, count: 16_000 * 1))

        // Immediately upon foreground stop (BEFORE async transcription completes), needsTranscription MUST be true!
        let stopped3 = await recorder.stopMeeting(expectedMeetingID: meetingID)
        let saved = try XCTUnwrap(stopped3)
        XCTAssertTrue(saved.needsTranscription, "P1.4: foreground stop must persist needsTranscription = true until all chunks finish")

        // Wait for transcription task (chunk-001 succeeds, chunk-002 fails returning nil)
        try await Task.sleep(for: .milliseconds(250))
        let afterPartial = try XCTUnwrap(companion.meetings.first(where: { $0.id == meetingID }))
        XCTAssertEqual(afterPartial.transcript.count, 1)
        XCTAssertEqual(afterPartial.transcript.first?.text, "Erster Chunk")
        XCTAssertTrue(afterPartial.needsTranscription, "P1.4: chunk-002 failure must keep needsTranscription = true")
    }

    // MARK: - 2nd Oracle Audit P1.5: Preroll Ordered BEFORE chunk-001.wav on Recovery & Deferred Transcription

    func testAudit2_P15_PrerollOrderedBeforeChunk001WithAccurateTimestamps() async throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let companion = makeCompanionStore(in: dir)
        var inBackground = true

        let recorder = TellMeetingRecorder(
            audio: OracleFakeAudio(),
            companion: companion,
            activity: OracleFakeActivity(),
            recordingsRoot: recordingsRoot,
            chunkDurationSeconds: 30.0,
            isWarmKeepaliveActive: { true },
            isInBackground: { inBackground },
            transcribeChunk: { url in
                url.lastPathComponent == "preroll-000.wav" ? "Vorlauf" : "Hauptteil"
            }
        )

        // Arm warm ring buffer with 5 s of preroll audio
        recorder.updateWarmSessionState(isWarm: true, expiresAt: Date().addingTimeInterval(300))
        recorder.ingestSamplesForTesting([Int16](repeating: 111, count: 16_000 * 5))
        XCTAssertEqual(recorder.startMeeting(), .move37WarmPreRoll)
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)

        // Record 12 s of main audio
        recorder.ingestSamplesForTesting([Int16](repeating: 222, count: 16_000 * 12))
        let stopped4 = await recorder.stopMeeting(expectedMeetingID: meetingID)
        _ = try XCTUnwrap(stopped4)

        // Resume in foreground: preroll-000.wav MUST transcribe FIRST at 00:00, chunk-001.wav SECOND at 00:05!
        inBackground = false
        recorder.resumePendingTranscriptionsIfPossible()
        try await Task.sleep(for: .milliseconds(150))

        let updated = try XCTUnwrap(companion.meetings.first(where: { $0.id == meetingID }))
        XCTAssertEqual(updated.transcript.map(\.text), ["Vorlauf", "Hauptteil"])
        XCTAssertEqual(updated.transcript.map(\.timestamp), ["00:00", "00:05"])
        XCTAssertFalse(updated.needsTranscription)
    }

    // MARK: - Oracle Re-Check P1 (remaining P1.4): Finalize Fails on Final Segment, Chunk 1 Transcribes, Recovery Rescues Chunk 2

    func testAudit2ReCheck_P14_FinalizeFailureOnLastSegmentThenRecoveryTranscribesBothChunksWithTimestamps() async throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let companion = makeCompanionStore(in: dir)

        // Allow chunk-001.wav (2 s) to write cleanly, then fail ONCE on finalize's chunk-002.wav (1 s),
        // leaving `segment-002.pcm.partial` on disk!
        let writeCount = OSAllocatedUnfairLock(initialState: 0)
        let recorder = TellMeetingRecorder(
            audio: OracleFakeAudio(),
            companion: companion,
            activity: OracleFakeActivity(),
            recordingsRoot: recordingsRoot,
            chunkDurationSeconds: 2.0,
            isInBackground: { false }, // Foreground!
            transcribeChunk: { url in
                switch url.lastPathComponent {
                case "chunk-001.wav": return "Erster Chunk"
                case "chunk-002.wav": return "Restsegment"
                default: return nil
                }
            },
            wavWriter: { samples, rate, url in
                let call = writeCount.withLock { n -> Int in
                    n += 1
                    return n
                }
                if call == 2 {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try WavWriter.data(samples: samples, sampleRate: rate, channels: 1).write(to: url, options: .atomic)
            }
        )

        XCTAssertEqual(recorder.startMeeting(), .directMoveColdStart)
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        // 2 s completes chunk-001.wav; 1 s sits in segment-002.pcm.partial
        recorder.ingestSamplesForTesting([Int16](repeating: 100, count: 16_000 * 2))
        recorder.ingestSamplesForTesting([Int16](repeating: 200, count: 16_000 * 1))

        // Foreground stop: finalize fails on chunk-002.wav; chunk-001.wav transcribes immediately,
        // BUT because segment-002.pcm.partial is still unresolved, needsTranscription MUST remain true!
        let stopped5 = await recorder.stopMeeting(expectedMeetingID: meetingID)
        let saved = try XCTUnwrap(stopped5)
        XCTAssertTrue(saved.isPartial)
        XCTAssertEqual(saved.audioChunkCount, 1)
        XCTAssertNotNil(saved.audioDirectoryName)
        XCTAssertTrue(saved.needsTranscription)

        try await Task.sleep(for: .milliseconds(150))
        let afterFirstPass = try XCTUnwrap(companion.meetings.first(where: { $0.id == meetingID }))
        XCTAssertEqual(afterFirstPass.transcript.map(\.text), ["Erster Chunk"])
        XCTAssertTrue(
            afterFirstPass.needsTranscription,
            "Oracle Re-Check P1: must NOT clear needsTranscription while segment-002.pcm.partial is unresolved!"
        )

        // Next launch: recovery rescues segment-002.pcm.partial -> chunk-002.wav, sees chunk count grew (1 -> 2),
        // keeps needsTranscription = true even though transcript is non-empty, and resumes transcription for BOTH chunks!
        let recoveredCount = recorder.cleanupOrphanedStateOnLaunch()
        XCTAssertEqual(recoveredCount, 1)
        try await Task.sleep(for: .milliseconds(200))

        let finalMeeting = try XCTUnwrap(companion.meetings.first(where: { $0.id == meetingID }))
        XCTAssertEqual(finalMeeting.audioChunkCount, 2)
        XCTAssertEqual(finalMeeting.transcript.map(\.text), ["Erster Chunk", "Restsegment"])
        XCTAssertEqual(finalMeeting.transcript.map(\.timestamp), ["00:00", "00:02"])
        XCTAssertFalse(finalMeeting.needsTranscription, "Only cleared once ALL rescued chunks are transcribed")
    }
}

@MainActor
private final class OracleFakeAudio: AudioManaging {
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    func requestPermission() async -> Bool { true }
    func startKeepalive() throws { isKeepaliveRunning = true }
    func stopKeepalive() { isKeepaliveRunning = false }
    func deactivateSession() { isKeepaliveRunning = false }
    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        fatalError("unused")
    }
    func startMeetingTap(microphone: MicrophoneChoice, onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {}
    func stopMeetingTap() {}
}

@MainActor
private final class OracleFakeActivity: TellMeetingActivityManaging {
    var hasOrphanedLiveActivity = false
    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {}
    func endWarmReady() {}
    func startMeeting(meetingID: String, startedAt: Date, includedPreRollSeconds: Int, isLocalOnly: Bool, localLabel: String?) {}
    func updateMeeting(stage: TellMeetingActivityAttributes.Stage, startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?, statusText: String) {}
    func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {}
    func endImmediately() { hasOrphanedLiveActivity = false }
}
