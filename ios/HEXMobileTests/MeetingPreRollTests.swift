import AVFAudio
import Foundation
import TellShared
import XCTest
@testable import Tell

final class MeetingPreRollTests: XCTestCase {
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

        // Move 37: promote warm → meeting with 0 cold audio tap startups! The „Vorlauf“ option is a
        // conscious choice for this meeting (Oracle #5 P1.6), never implied by the warm session.
        recorder.includesPreRoll = true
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

    // MARK: - Oracle #5 trust P0s (Welle O5)

    /// Sofortstart: a warm session only keeps Tell ready. Starting a meeting records from now;
    /// the buffered lead-in joins only when „Vorlauf“ was chosen for this meeting.
    @MainActor
    func testInstantStartFromWarmSessionNeverImpliesPreRoll() async throws {
        let dir = try makeTempDir()
        let audio = FakeMeetingAudioManager()
        audio.isKeepaliveRunning = true
        let activity = SpyMeetingActivity()
        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: makeCompanionStore(in: dir),
            activity: activity,
            recordingsRoot: dir.appendingPathComponent("MeetingsAudio", isDirectory: true),
            ringBufferSeconds: 60.0,
            chunkDurationSeconds: 30.0,
            isWarmKeepaliveActive: { audio.isKeepaliveRunning }
        )
        recorder.updateWarmSessionState(isWarm: true, expiresAt: Date().addingTimeInterval(600))
        recorder.ingestSamplesForTesting([Int16](repeating: 900, count: 15 * 16_000))
        XCTAssertFalse(recorder.includesPreRoll, "Vorlauf is opt-in, off by default")

        XCTAssertNotNil(recorder.startMeeting())
        XCTAssertEqual(recorder.includedPreRollSeconds, 0, "ab jetzt: nothing from before the tap")
        XCTAssertEqual(activity.lastStartedPreRollSeconds, 0)
        recorder.ingestSamplesForTesting([Int16](repeating: 100, count: 16_000))
        let stopped = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped)
        XCTAssertEqual(saved.includedPreRollSeconds, 0)
        XCTAssertEqual(saved.audioChunkCount, 1, "no preroll-000.wav without the opt-in")
        XCTAssertFalse(recorder.includesPreRoll, "the choice never carries over to the next meeting")
    }

    /// The Home Screen widget's „Aufnehmen“ starts a meeting; tapped again it never stops one,
    /// and on an interrupted meeting it resumes instead.
    @MainActor
    func testWidgetStartNeverStopsARunningMeeting() async throws {
        let dir = try makeTempDir()
        let audio = FakeMeetingAudioManager()
        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: makeCompanionStore(in: dir),
            activity: SpyMeetingActivity(),
            recordingsRoot: dir.appendingPathComponent("MeetingsAudio", isDirectory: true),
            ringBufferSeconds: 60.0,
            chunkDurationSeconds: 30.0,
            isWarmKeepaliveActive: { false }
        )

        let firstFailure = await recorder.handleSystemCommand(.startMeeting)
        XCTAssertNil(firstFailure)
        XCTAssertTrue(recorder.isMeetingActive)
        let meetingID = try XCTUnwrap(recorder.activeMeetingID)
        recorder.ingestSamplesForTesting([Int16](repeating: 300, count: 16_000))

        let secondFailure = await recorder.handleSystemCommand(.startMeeting)
        XCTAssertNil(secondFailure)
        XCTAssertTrue(recorder.isMeetingActive, "a second widget tap must not stop the meeting")
        XCTAssertEqual(recorder.activeMeetingID, meetingID, "and must not start another one")
        XCTAssertEqual(audio.startMeetingTapCount, 1)

        recorder.handleAudioSystemEvent(.interruptionBegan)
        XCTAssertTrue(recorder.isInterrupted)
        _ = await recorder.handleSystemCommand(.startMeeting)
        XCTAssertTrue(recorder.isMeetingActive)
        XCTAssertFalse(recorder.isInterrupted, "the widget resumes an interrupted meeting")
        XCTAssertEqual(recorder.activeMeetingID, meetingID)

        // The Control Center toggle keeps its own meaning: it does stop.
        _ = await recorder.handleSystemCommand(.startOrToggleMeeting)
        try await waitUntil { !recorder.isMeetingActive }
    }

    /// A Lokal meeting's customer label never reaches the Lock Screen: whatever the recorder
    /// hands the Live Activity becomes a `lockScreenState` without the label, in every stage.
    @MainActor
    func testLiveActivityNeverCarriesTheCustomerName() async throws {
        let dir = try makeTempDir()
        let audio = FakeMeetingAudioManager()
        let activity = CapturingMeetingActivity()
        let recorder = TellMeetingRecorder(
            audio: audio,
            companion: makeCompanionStore(in: dir),
            activity: activity,
            recordingsRoot: dir.appendingPathComponent("MeetingsAudio", isDirectory: true),
            ringBufferSeconds: 60.0,
            chunkDurationSeconds: 30.0,
            isWarmKeepaliveActive: { false }
        )
        let customer = "Praxis Dr. Sommerfeld"
        recorder.isLocalOnly = true
        recorder.localLabel = customer

        XCTAssertNotNil(recorder.startMeeting())
        recorder.ingestSamplesForTesting([Int16](repeating: 300, count: 16_000))
        recorder.handleAudioSystemEvent(.interruptionBegan)
        _ = await recorder.handleSystemCommand(.resumeMeeting)
        _ = await recorder.stopMeeting()
        XCTAssertFalse(activity.calls.isEmpty)

        for call in activity.calls {
            let state = TellMeetingActivityAttributes.lockScreenState(
                stage: call.stage,
                startedAt: Date(),
                includedPreRollSeconds: 0,
                markerCount: 0,
                isLocalOnly: true,
                statusText: call.statusText
            )
            XCTAssertNil(state.localLabel)
            let encoded = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
            XCTAssertFalse(encoded.contains("Sommerfeld"), "\(call.stage): \(encoded)")
            for stale in [false, true] {
                let headline = TellMeetingActivityAttributes.headline(of: state, isStale: stale)
                XCTAssertFalse(headline.contains("Sommerfeld"), headline)
            }
        }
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
        pausedAt: Date?,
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

/// Records every Live Activity state the recorder asks for, with the text it would show.
@MainActor
private final class CapturingMeetingActivity: TellMeetingActivityManaging {
    struct Call { let stage: TellMeetingActivityAttributes.Stage; let statusText: String }
    var calls: [Call] = []
    var hasOrphanedLiveActivity = false

    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {
        calls.append(Call(stage: .warmReady, statusText: "Tell · Bereit"))
    }
    func endWarmReady() {}
    func startMeeting(meetingID: String, startedAt: Date, includedPreRollSeconds: Int, isLocalOnly: Bool, localLabel: String?) {
        calls.append(Call(stage: .recording, statusText: "Aufnahme"))
    }
    func updateMeeting(
        stage: TellMeetingActivityAttributes.Stage,
        startedAt: Date,
        pausedAt: Date?,
        includedPreRollSeconds: Int,
        markerCount: Int,
        isLocalOnly: Bool,
        localLabel: String?,
        statusText: String
    ) {
        calls.append(Call(stage: stage, statusText: statusText))
    }
    func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {
        calls.append(Call(stage: .saved, statusText: "Meeting gesichert"))
    }
    func failMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {
        calls.append(Call(stage: .unsaved, statusText: "Nicht gesichert"))
    }
    func endImmediately() {}
}
