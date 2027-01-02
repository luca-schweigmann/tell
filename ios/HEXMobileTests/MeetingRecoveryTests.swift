import AVFAudio
import Foundation
import os
import TellShared
import XCTest
@testable import Tell

@MainActor
final class MeetingRecoveryTests: XCTestCase {
    override func tearDown() async throws {
        TellAudioSessionOwner.shared.reset()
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

    func testKeyboardRecordingURLUsesPersistentKeyboardRecordingsDirectory() throws {
        let url = KeyboardInterruptedRecording.recordingURL(for: "job-test-123")
        XCTAssertEqual(url.lastPathComponent, "keyboard-job-test-123.wav")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "KeyboardRecordings")
        let excluded = try url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(excluded, true)
    }

    func testBackgroundStopQueuesForegroundTranscriptionWithExactSampleCountTimestampsAndIdempotentStop() async throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let companion = makeCompanionStore(in: dir)
        let audio = RecoveryAudio()
        let activity = RecoveryActivity()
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
        await recorder.transcriptionWorker.waitUntilIdle()

        let updated = try XCTUnwrap(companion.meetings.first(where: { $0.id == firstID }))
        XCTAssertFalse(updated.needsTranscription, "Foreground transcription must clear needsTranscription")
        XCTAssertEqual(updated.transcript.count, 2)
        XCTAssertEqual(updated.transcript[0].timestamp, "00:00")
        XCTAssertEqual(updated.transcript[1].timestamp, "00:12", "Timestamp must come from actual WAV sample count (12 s), NOT fixed 30 s!")
    }

    func testCrashBetweenManifestWriteAndAddMeetingStillRecoversAndPreservesEdits() throws {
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
            audio: RecoveryAudio(),
            companion: companion,
            activity: RecoveryActivity(),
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

    func testMissingOrCorruptedManifestFailsClosedToLocalOnlyAndNeverSyncs() throws {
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
            audio: RecoveryAudio(),
            companion: companion,
            activity: RecoveryActivity(),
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

    func testTransientChunkWriteFailurePreservesAllSamplesAndContent() throws {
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

    func testFinalizeWriteFailureMarksPartialAndPreservesAudioDirectoryAndUnreadablePartialSurvivesRecover() async throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let companion = makeCompanionStore(in: dir)
        let recorder = TellMeetingRecorder(
            audio: RecoveryAudio(),
            companion: companion,
            activity: RecoveryActivity(),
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

    func testPrerollOrderedBeforeChunk001WithAccurateTimestamps() async throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let companion = makeCompanionStore(in: dir)
        var inBackground = true

        let recorder = TellMeetingRecorder(
            audio: RecoveryAudio(),
            companion: companion,
            activity: RecoveryActivity(),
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
        XCTAssertEqual(recorder.startMeeting(includingPreRoll: true), .move37WarmPreRoll)
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)

        // Record 12 s of main audio
        recorder.ingestSamplesForTesting([Int16](repeating: 222, count: 16_000 * 12))
        let stopped4 = await recorder.stopMeeting(expectedMeetingID: meetingID)
        _ = try XCTUnwrap(stopped4)

        // Resume in foreground: preroll-000.wav MUST transcribe FIRST at 00:00, chunk-001.wav SECOND at 00:05!
        inBackground = false
        recorder.resumePendingTranscriptionsIfPossible()
        await recorder.transcriptionWorker.waitUntilIdle()

        let updated = try XCTUnwrap(companion.meetings.first(where: { $0.id == meetingID }))
        XCTAssertEqual(updated.transcript.map(\.text), ["Vorlauf", "Hauptteil"])
        XCTAssertEqual(updated.transcript.map(\.timestamp), ["00:00", "00:05"])
        XCTAssertFalse(updated.needsTranscription)
    }

    func testFinalizeFailureOnLastSegmentThenRecoveryTranscribesBothChunksWithTimestamps() async throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let companion = makeCompanionStore(in: dir)

        // Allow chunk-001.wav (2 s) to write cleanly, then fail ONCE on finalize's chunk-002.wav (1 s),
        // leaving `segment-002.pcm.partial` on disk!
        let writeCount = OSAllocatedUnfairLock(initialState: 0)
        let recorder = TellMeetingRecorder(
            audio: RecoveryAudio(),
            companion: companion,
            activity: RecoveryActivity(),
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

        await recorder.transcriptionWorker.waitUntilIdle()
        let afterFirstPass = try XCTUnwrap(companion.meetings.first(where: { $0.id == meetingID }))
        XCTAssertEqual(afterFirstPass.transcript.map(\.text), ["Erster Chunk"])
        XCTAssertTrue(
            afterFirstPass.needsTranscription,
            "must NOT clear needsTranscription while segment-002.pcm.partial is unresolved!"
        )

        // Next launch: recovery rescues segment-002.pcm.partial -> chunk-002.wav, sees chunk count grew (1 -> 2),
        // keeps needsTranscription = true even though transcript is non-empty, and resumes transcription for BOTH chunks!
        let recoveredCount = recorder.cleanupOrphanedStateOnLaunch()
        XCTAssertEqual(recoveredCount, 1)
        await recorder.transcriptionWorker.waitUntilIdle()

        let finalMeeting = try XCTUnwrap(companion.meetings.first(where: { $0.id == meetingID }))
        XCTAssertEqual(finalMeeting.audioChunkCount, 2)
        XCTAssertEqual(finalMeeting.transcript.map(\.text), ["Erster Chunk", "Restsegment"])
        XCTAssertEqual(finalMeeting.transcript.map(\.timestamp), ["00:00", "00:02"])
        XCTAssertFalse(finalMeeting.needsTranscription, "Only cleared once ALL rescued chunks are transcribed")
    }
}

@MainActor
private final class RecoveryAudio: AudioManaging {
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
private final class RecoveryActivity: TellMeetingActivityManaging {
    var hasOrphanedLiveActivity = false
    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {}
    func endWarmReady() {}
    func startMeeting(meetingID: String, startedAt: Date, includedPreRollSeconds: Int, isLocalOnly: Bool, localLabel: String?) {}
    func updateMeeting(stage: TellMeetingActivityAttributes.Stage, startedAt: Date, pausedAt: Date?, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?, statusText: String) {}
    func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {}
    func endImmediately() { hasOrphanedLiveActivity = false }
}
