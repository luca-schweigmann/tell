import AVFAudio
import Foundation
import TellCore
import TellMeetings
import TellSync
import XCTest
@testable import Tell

/// Phase 1 Step 1 (Build 15) verification tests:
/// - `TellAudioRingBuffer` (Move 37: exact 60 s cap, wrap-around order, 0 disk bytes, clear on warm expiry)
/// - `TellAudioSpool` (pre-roll flush + 30 s WAV chunk rotation + `FileProtectionType.completeUnlessOpen`)
/// - Call / Siri interruption state machine (`.began` flushes + marker; `.ended(.shouldResume)` resumes cleanly)
/// - `MicrophoneRoute.categoryOptions` has NO `.duckOthers` (`D-004`)
/// - Move 37 (`warm` → `persist = true` with pre-roll) vs Direct Move fallback (`cold` → fresh start)
/// - `Lokal` (`POINT`/`Kunde`) meetings NEVER enter `TellSync` (`0 bytes synced`)
final class TellMeetingSpikeTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-meeting-spike-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - 1. TellAudioRingBuffer (60 s RAM-Only Move 37)

    func testRingBufferEnforcesExact60SecondCapAndWrapAroundOrder() {
        let fullBuffer = TellAudioRingBuffer()
        XCTAssertEqual(fullBuffer.sampleRate, 16_000)
        XCTAssertEqual(fullBuffer.capacitySamples, 960_000, "exact 60 s at 16 kHz = 960,000 samples")
        XCTAssertEqual(fullBuffer.maxDurationSeconds, 60.0, accuracy: 0.001)
        XCTAssertTrue(fullBuffer.isEmpty)

        // Small deterministic ring buffer (10 samples) to verify wrap-around order precisely.
        let ring = TellAudioRingBuffer(maxDurationSeconds: 1.0, sampleRate: 10)
        XCTAssertEqual(ring.capacitySamples, 10)

        ring.append([1, 2, 3, 4, 5, 6])
        XCTAssertEqual(ring.bufferedSampleCount, 6)
        XCTAssertEqual(ring.snapshot(), [1, 2, 3, 4, 5, 6])

        // Wrap around past capacity: keeps last 10 samples in exact chronological order.
        ring.append([7, 8, 9, 10, 11, 12, 13])
        XCTAssertEqual(ring.bufferedSampleCount, 10)
        XCTAssertEqual(ring.snapshot(), [4, 5, 6, 7, 8, 9, 10, 11, 12, 13])

        // Append larger than capacity: keeps only the tail `capacity` samples.
        ring.append(Array(Int16(100)...Int16(125)))
        XCTAssertEqual(ring.bufferedSampleCount, 10)
        XCTAssertEqual(ring.snapshot(), Array(Int16(116)...Int16(125)))

        // Drain returns chronological order and zeroes/clears RAM immediately.
        let drained = ring.drain()
        XCTAssertEqual(drained, Array(Int16(116)...Int16(125)))
        XCTAssertTrue(ring.isEmpty)
        XCTAssertEqual(ring.bufferedSampleCount, 0)
        XCTAssertEqual(ring.snapshot(), [])

        // Clear wipes RAM immediately (e.g. when warm session expires).
        ring.append([42, 43, 44])
        XCTAssertEqual(ring.bufferedSampleCount, 3)
        ring.clear()
        XCTAssertTrue(ring.isEmpty)
        XCTAssertEqual(ring.bufferedSampleCount, 0)
    }

    @MainActor
    func testWarmRingBufferWritesZeroBytesToDiskAndClearsOnWarmExpiry() throws {
        let dir = try makeTempDir()
        let recordingsRoot = dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
        let audio = FakeMeetingAudioManager()
        let companion = makeCompanionStore(in: dir)
        let activity = SpyMeetingActivity()

        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: companion,
            activity: activity,
            recordingsRoot: recordingsRoot,
            ringBufferSeconds: 60.0,
            chunkDurationSeconds: 30.0
        )

        // Arm warm session (Move 37) and feed 10 seconds of audio into RAM.
        let expires = Date().addingTimeInterval(900)
        recorder.updateWarmSessionState(isWarm: true, expiresAt: expires)
        XCTAssertTrue(recorder.isWarmArmed)
        // Build 20: warm-only never launches a Meeting Live Activity; pre-roll still arms.
        XCTAssertEqual(activity.warmReadyCalls, 0)

        let tenSeconds = [Int16](repeating: 1234, count: 160_000)
        recorder.ingestSamplesForTesting(tenSeconds)
        XCTAssertEqual(recorder.ringBuffer.bufferedSampleCount, 160_000)
        XCTAssertEqual(recorder.bufferedPreRollSeconds, 10)

        // Hard invariant (`D-019 E1`): 0 bytes written to disk while warm/idle!
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: recordingsRoot.path),
            "warm RAM pre-roll must never create files or directories on disk before persist = true"
        )

        // Warm session expires → RAM buffer is wiped immediately, still 0 bytes on disk.
        recorder.updateWarmSessionState(isWarm: false, expiresAt: nil)
        XCTAssertFalse(recorder.isWarmArmed)
        XCTAssertEqual(recorder.ringBuffer.bufferedSampleCount, 0)
        XCTAssertEqual(recorder.bufferedPreRollSeconds, 0)
        XCTAssertEqual(activity.endWarmReadyCalls, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordingsRoot.path))
    }

    // MARK: - 2. TellAudioSpool (Pre-Roll Flush + 30-s Rotation + completeUnlessOpen)

    func testAudioSpoolFlushesPreRollRotates30sChunksAndSetsCompleteUnlessOpen() throws {
        let dir = try makeTempDir()
        let spoolDir = dir.appendingPathComponent("meeting-001", isDirectory: true)
        // Use 1 kHz sample rate in unit test so 30 s = 30,000 samples (fast + exact 30 s semantics).
        let spool = TellAudioSpool(directory: spoolDir, chunkDurationSeconds: 30.0, sampleRate: 1_000)

        // Before start/append, directory is untouched (0 disk writes).
        XCTAssertFalse(FileManager.default.fileExists(atPath: spoolDir.path))
        XCTAssertEqual(TellAudioSpool.requiredFileProtection, .completeUntilFirstUserAuthentication)

        // Start with 5 s of pre-roll → immediately writes preroll-000.wav.
        let preRoll = (0..<5_000).map { Int16($0 % 200) }
        let preRollURL = try spool.start(preRoll: preRoll)
        XCTAssertEqual(preRollURL?.lastPathComponent, "preroll-000.wav")
        XCTAssertEqual(spool.writtenChunkCount, 1)

        // Append 70 s of audio → rotates two full 30-s chunks (chunk-001, chunk-002), 10 s pending.
        let live70s = [Int16](repeating: 777, count: 70_000)
        let rotated = try spool.append(live70s)
        XCTAssertEqual(rotated.map(\.lastPathComponent), ["chunk-001.wav", "chunk-002.wav"])
        XCTAssertEqual(spool.writtenChunkCount, 3)

        // Finalize flushes remaining 10 s as chunk-003.wav.
        let summary = try spool.finalize()
        XCTAssertTrue(summary.hasPreRoll)
        XCTAssertEqual(summary.preRollSeconds, 5.0, accuracy: 0.001)
        XCTAssertEqual(summary.totalDuration, 75.0, accuracy: 0.001)
        XCTAssertEqual(
            summary.chunkURLs.map(\.lastPathComponent),
            ["preroll-000.wav", "chunk-001.wav", "chunk-002.wav", "chunk-003.wav"]
        )

        // Verify WAV headers, exact sample counts, backup exclusion, and FileProtectionType.
        let preRollAudio = try WavReader.read(summary.chunkURLs[0].path)
        XCTAssertEqual(preRollAudio.sampleRate, 1_000)
        XCTAssertEqual(preRollAudio.channels, 1)
        XCTAssertEqual(preRollAudio.samples, preRoll)

        let chunk1Audio = try WavReader.read(summary.chunkURLs[1].path)
        XCTAssertEqual(chunk1Audio.samples.count, 30_000)
        let chunk3Audio = try WavReader.read(summary.chunkURLs[3].path)
        XCTAssertEqual(chunk3Audio.samples.count, 10_000)

        for url in summary.chunkURLs {
            let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(values.isExcludedFromBackup, true)
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            if let protection = attrs[.protectionKey] as? FileProtectionType {
                XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
            }
        }
    }

    // MARK: - 3. Interruption State Machine (Call / Siri)

    @MainActor
    func testInterruptionBeganFlushesChunkAddsMarkerAndEndedShouldResumeRestartsCleanly() async throws {
        let dir = try makeTempDir()
        let audio = FakeMeetingAudioManager()
        let companion = makeCompanionStore(in: dir)
        let activity = SpyMeetingActivity()
        var clock = Date(timeIntervalSince1970: 1_750_000_000)

        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: companion,
            activity: activity,
            recordingsRoot: dir.appendingPathComponent("MeetingsAudio", isDirectory: true),
            ringBufferSeconds: 60.0,
            chunkDurationSeconds: 30.0,
            now: { clock }
        )

        // Cold start meeting (Direct Move) and ingest 4 s of audio (< 30 s chunk threshold).
        XCTAssertEqual(recorder.startMeeting(), .directMoveColdStart)
        XCTAssertEqual(audio.startMeetingTapCount, 1)
        recorder.ingestSamplesForTesting([Int16](repeating: 321, count: 64_000))
        XCTAssertEqual(recorder.writtenChunkCount, 0, "4 s still buffered before 30 s rotation")

        // Phone call arrives at t = 12 s → flushes buffered 4 s to chunk-001.wav immediately!
        clock = clock.addingTimeInterval(12)
        recorder.handleAudioSystemEvent(.interruptionBegan)
        XCTAssertTrue(recorder.isInterrupted)
        XCTAssertEqual(audio.stopMeetingTapCount, 1)
        await recorder.interruptionFlush?.value
        XCTAssertEqual(recorder.writtenChunkCount, 1, "interruptionBegan must flush active chunk to disk")
        XCTAssertEqual(recorder.markers.count, 1)
        XCTAssertEqual(recorder.markers.first?.kind, .interrupted)
        XCTAssertEqual(recorder.markers.first?.label, "Unterbrochen (Anruf/Siri)")
        XCTAssertEqual(recorder.markers.first?.timelineMarker.kind, .gap)
        XCTAssertEqual(activity.lastUpdatedStage, .interrupted)

        // Interruption ends with shouldResume == false → stays interrupted, chunks safe.
        clock = clock.addingTimeInterval(10)
        XCTAssertFalse(recorder.handleInterruptionEnded(shouldResume: false))
        XCTAssertTrue(recorder.isInterrupted)

        // Interruption ends with shouldResume == true → reactivates tap and logs "Fortgesetzt".
        clock = clock.addingTimeInterval(20)
        XCTAssertTrue(recorder.handleInterruptionEnded(shouldResume: true))
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(audio.startMeetingTapCount, 2, "must reactivate meeting audio tap on resume")
        XCTAssertEqual(recorder.markers.count, 2)
        XCTAssertEqual(recorder.markers.last?.kind, .resumed)
        XCTAssertEqual(recorder.markers.last?.label, "Fortgesetzt")
        XCTAssertEqual(recorder.markers.last?.timelineMarker.kind, .trackStarted)
        XCTAssertEqual(activity.lastUpdatedStage, .recording)

        // Ingest 3 s after resume and stop cleanly → 2 sequential chunks saved + both markers stored.
        recorder.ingestSamplesForTesting([Int16](repeating: 654, count: 48_000))
        clock = clock.addingTimeInterval(5)
        let stopped1 = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped1)
        XCTAssertEqual(saved.audioChunkCount, 2)
        XCTAssertEqual(saved.markers.count, 2)
        XCTAssertEqual(saved.timelineMarkers.map(\.kind), [.gap, .trackStarted])
    }

    // MARK: - 4. MicrophoneRoute.categoryOptions (`D-004` Musik bleibt an — NO .duckOthers)

    func testMicrophoneRouteCategoryOptionsNeverIncludeDuckOthers() {
        let withoutBT = MicrophoneRoute.categoryOptions(allowingBluetooth: false)
        XCTAssertTrue(withoutBT.contains(.mixWithOthers))
        XCTAssertTrue(withoutBT.contains(.allowBluetoothA2DP))
        XCTAssertTrue(withoutBT.contains(.defaultToSpeaker))
        XCTAssertFalse(withoutBT.contains(.allowBluetoothHFP))
        XCTAssertFalse(withoutBT.contains(.duckOthers), "D-004: .duckOthers must be removed")

        let withBT = MicrophoneRoute.categoryOptions(allowingBluetooth: true)
        XCTAssertTrue(withBT.contains(.mixWithOthers))
        XCTAssertTrue(withBT.contains(.allowBluetoothHFP))
        XCTAssertTrue(withBT.contains(.allowBluetoothA2DP))
        XCTAssertTrue(withBT.contains(.defaultToSpeaker))
        XCTAssertFalse(withBT.contains(.duckOthers), "D-004: .duckOthers must be removed even with Bluetooth")
    }

    // MARK: - 5. Move 37 vs Direct Move Fallback & Lokal Privacy (`D-019 E3`)

    @MainActor
    func testMove37WarmStartIncludesPreRollWithoutColdAudioActivationAndRespectsLokalPrivacy() async throws {
        let dir = try makeTempDir()
        let audio = FakeMeetingAudioManager()
        audio.isKeepaliveRunning = true
        let companion = makeCompanionStore(in: dir)
        let activity = SpyMeetingActivity()
        var clock = Date(timeIntervalSince1970: 1_750_100_000)

        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: companion,
            activity: activity,
            recordingsRoot: dir.appendingPathComponent("MeetingsAudio", isDirectory: true),
            ringBufferSeconds: 60.0,
            chunkDurationSeconds: 30.0,
            now: { clock },
            isWarmKeepaliveActive: { audio.isKeepaliveRunning }
        )

        // Lock as Lokal · POINT (`D-019 E3`).
        recorder.isLocalOnly = true
        recorder.localLabel = "POINT"

        // Arm warm session and buffer 15 s in RAM (0 disk writes).
        recorder.updateWarmSessionState(isWarm: true, expiresAt: clock.addingTimeInterval(600))
        recorder.ingestSamplesForTesting([Int16](repeating: 900, count: 15 * 16_000))

        // Move 37: promote warm → meeting with 0 cold audio tap startups!
        let path = recorder.startMeeting()
        XCTAssertEqual(path, .move37WarmPreRoll)
        XCTAssertEqual(audio.startMeetingTapCount, 0, "Move 37 must NOT cold-restart AVAudioEngine")
        XCTAssertEqual(recorder.includedPreRollSeconds, 15)
        XCTAssertEqual(activity.lastStartedPreRollSeconds, 15)

        // Ingest 5 s live audio and drop a Lock-Screen marker.
        clock = clock.addingTimeInterval(5)
        recorder.ingestSamplesForTesting([Int16](repeating: 450, count: 5 * 16_000))
        let marker = try XCTUnwrap(recorder.addMarker(label: "Marker"))
        // Build 21 (P1 #7): markers sit on the transcript's timeline, which starts with the
        // 15 s pre-roll: 15 s + 5 s live.
        XCTAssertEqual(marker.offsetSeconds, 20, accuracy: 0.01)
        XCTAssertEqual(marker.kind, .highlight)

        // Stop meeting → saves preroll-000.wav + chunk-001.wav and persists as Lokal · POINT.
        let stopped2 = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped2)
        XCTAssertTrue(saved.isLocalOnly)
        XCTAssertEqual(saved.privacyDisplayLabel, "Lokal · POINT")
        XCTAssertEqual(saved.includedPreRollSeconds, 15)
        XCTAssertEqual(saved.audioChunkCount, 2, "preroll-000.wav + chunk-001.wav")
        XCTAssertEqual(saved.markers.count, 1)

        // Hard Privacy Invariant (`D-019 E3`): Lokal meeting NEVER enters TellSync snapshot (0 bytes synced)!
        let snapshot = TellSyncController.buildSyncSnapshot(
            glossary: companion.glossary,
            snippets: companion.snippets,
            meetings: companion.meetings
        )
        XCTAssertTrue(snapshot.notes.isEmpty, "Lokal POINT meeting must NEVER enter TellSync snapshot")
        XCTAssertTrue(companion.meetingStore.loadStandardOnly().isEmpty)
        XCTAssertEqual(companion.meetingStore.loadAll().map(\.id), [saved.id])
    }

    @MainActor
    func testDirectMoveColdStartStartsFreshWithoutPreRoll() async throws {
        let dir = try makeTempDir()
        let audio = FakeMeetingAudioManager()
        audio.isKeepaliveRunning = false
        let companion = makeCompanionStore(in: dir)
        let activity = SpyMeetingActivity()

        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: companion,
            activity: activity,
            recordingsRoot: dir.appendingPathComponent("MeetingsAudio", isDirectory: true),
            ringBufferSeconds: 60.0,
            chunkDurationSeconds: 30.0,
            isWarmKeepaliveActive: { false }
        )

        let path = recorder.startMeeting()
        XCTAssertEqual(path, .directMoveColdStart)
        XCTAssertEqual(audio.startMeetingTapCount, 1, "Direct Move starts AVAudioEngine tap cold")
        XCTAssertEqual(recorder.includedPreRollSeconds, 0)

        recorder.ingestSamplesForTesting([Int16](repeating: 100, count: 16_000))
        let stopped3 = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped3)
        XCTAssertEqual(saved.includedPreRollSeconds, 0)
        XCTAssertEqual(saved.audioChunkCount, 1, "only chunk-001.wav, no preroll-000.wav")
        XCTAssertFalse(saved.isLocalOnly)
    }

    // MARK: - Helpers

    @MainActor
    private func makeCompanionStore(in dir: URL) -> TellCompanionStore {
        TellCompanionStore(
            historyStore: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
            meetingStore: TellMeetingStore(directory: dir),
            glossaryStore: TellGlossaryStore(directory: dir),
            snippetStore: TellSnippetStore(directory: dir),
            sync: TellSyncController(directory: dir.appendingPathComponent("sync"))
        )
    }
}

@MainActor
private final class FakeMeetingAudioManager: AudioManaging {
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    var onKeepaliveAudioBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?

    var startMeetingTapCount = 0
    var stopMeetingTapCount = 0
    var deactivateCount = 0

    func requestPermission() async -> Bool { true }
    func startKeepalive() throws { isKeepaliveRunning = true }
    func stopKeepalive() { isKeepaliveRunning = false }
    func deactivateSession() {
        isKeepaliveRunning = false
        deactivateCount += 1
    }

    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        throw CocoaError(.featureUnsupported)
    }

    func startMeetingTap(
        microphone: MicrophoneChoice,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws {
        startMeetingTapCount += 1
        onKeepaliveAudioBuffer = onBuffer
        isKeepaliveRunning = true
    }

    func stopMeetingTap() {
        stopMeetingTapCount += 1
        isKeepaliveRunning = false
    }
}

@MainActor
private final class SpyMeetingActivity: TellMeetingActivityManaging {
    var warmReadyCalls = 0
    var endWarmReadyCalls = 0
    var lastStartedPreRollSeconds: Int?
    var lastUpdatedStage: TellMeetingActivityAttributes.Stage?
    var finishCalls = 0

    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {
        warmReadyCalls += 1
    }

    func endWarmReady() {
        endWarmReadyCalls += 1
    }

    func startMeeting(
        meetingID: String,
        startedAt: Date,
        includedPreRollSeconds: Int,
        isLocalOnly: Bool,
        localLabel: String?
    ) {
        lastStartedPreRollSeconds = includedPreRollSeconds
        lastUpdatedStage = .recording
    }

    func updateMeeting(
        stage: TellMeetingActivityAttributes.Stage,
        startedAt: Date,
        includedPreRollSeconds: Int,
        markerCount: Int,
        isLocalOnly: Bool,
        localLabel: String?,
        statusText: String
    ) {
        lastUpdatedStage = stage
    }

    func finishMeeting(
        startedAt: Date,
        includedPreRollSeconds: Int,
        markerCount: Int,
        isLocalOnly: Bool,
        localLabel: String?
    ) {
        finishCalls += 1
    }

    func endImmediately() {}
}
