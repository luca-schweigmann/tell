import AVFAudio
import Foundation
import TellMeetings
import TellShared
import XCTest
@testable import Tell

/// The user pauses a meeting and continues in the same one (parity with the Mac, #296).
@MainActor
final class MeetingPauseTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_790_000_000)
    private let audio = PauseAudio()
    private let activity = PauseActivity()
    private let worker = TellMeetingTranscriptionWorker()

    func testPauseAndResumeStayOneMeetingWithEverySampleBeforeAndNoneFromThePause() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let recorder = makeRecorder(dir, companion) { $0.lastPathComponent == "chunk-001.wav" ? "Vor der Pause" : "Nach der Pause" }
        recorder.startMeeting()
        let id = try XCTUnwrap(recorder.activeMeetingID)
        speak(0..<24_000, into: recorder) // 1.5 s, still far from a full chunk

        XCTAssertTrue(recorder.pauseMeeting())
        XCTAssertFalse(recorder.pauseMeeting(), "a double tap changes nothing")
        XCTAssertTrue(recorder.isPaused)
        XCTAssertTrue(recorder.isMeetingActive)
        XCTAssertFalse(audio.isKeepaliveRunning, "the microphone is closed")
        XCTAssertTrue(audio.isSessionReleased)
        XCTAssertEqual(recorder.elapsedSeconds, 1.5, accuracy: 0.001)
        await recorder.interruptionFlush?.value
        XCTAssertEqual(recorder.writtenChunkCount, 1, "what was said is on disk before the pause goes on")

        recorder.ingestSamplesForTesting([Int16](repeating: -7, count: 16_000))
        try audio.deliver([Int16](repeating: -7, count: 1_600))
        XCTAssertNil(recorder.addMarker(), "nothing is said in a pause")
        clock += 300

        XCTAssertTrue(recorder.resumeMeeting())
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(recorder.activeMeetingID, id)
        XCTAssertEqual(audio.startMeetingTapCount, 2, "a fresh tap reads the current input format")
        speak(24_000..<48_000, into: recorder)
        let stopped = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped)
        await worker.waitUntilIdle()

        XCTAssertEqual(companion.meetings.map(\.id), [id])
        let folder = try folder(of: saved, in: dir)
        XCTAssertEqual(try pcm(in: folder), numbered(0..<48_000))
        let manifest = try XCTUnwrap(TellAudioSpool.readManifest(in: folder))
        XCTAssertEqual(manifest.state, .completed)
        XCTAssertEqual(manifest.segments.compactMap(\.offsetSeconds), [0, 301.5])
        XCTAssertEqual(saved.markers.map(\.label), ["Pausiert", "Fortgesetzt"])
        XCTAssertEqual(saved.timelineMarkers.map { $0.isPause || $0.isResume }, [true, true], "the Mac reads the same pause")
        XCTAssertEqual(try XCTUnwrap(saved.duration), 303, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(saved.recordedDuration), 3, accuracy: 0.001)
        XCTAssertEqual(saved.durationText, "1 min")
        XCTAssertFalse(saved.isPartial)

        let done = try XCTUnwrap(companion.meetings.first)
        XCTAssertEqual(done.transcript.map(\.text), ["Vor der Pause", "Nach der Pause"])
        XCTAssertEqual(done.transcript.map(\.timestamp), ["00:00", "05:01"])
        XCTAssertEqual(done.pausesBeforeTurns, [done.transcript[1].id: "00:01–05:01"])
    }

    func testStopInAPauseSavesEverythingAndReportsNoFault() async throws {
        let dir = try makeTempDir()
        let companion = makeCompanion(in: dir)
        let recorder = makeRecorder(dir, companion) { _ in "Letzter Satz" }
        recorder.startMeeting()
        speak(0..<16_000, into: recorder)
        recorder.addMarker(label: "Wichtig")
        speak(16_000..<40_000, into: recorder)
        recorder.pauseMeeting()
        clock += 600
        XCTAssertFalse(recorder.checkCaptureWatchdog(), "a closed microphone is no dropout")

        let stopped = await recorder.stopMeeting() // the pause's flush may still be queued
        let saved = try XCTUnwrap(stopped)
        await worker.waitUntilIdle()

        XCTAssertNil(recorder.lastError)
        XCTAssertEqual(activity.finishCalls, 1)
        XCTAssertFalse(saved.isPartial)
        XCTAssertEqual(saved.markers.map(\.label), ["Wichtig", "Pausiert"])
        XCTAssertEqual(saved.typedNotes, [])
        XCTAssertEqual(try XCTUnwrap(saved.duration), 2.5, accuracy: 0.001, "the meeting ends where the pause began")
        XCTAssertEqual(saved.recordedDuration, saved.duration)
        let folder = try folder(of: saved, in: dir)
        XCTAssertEqual(try pcm(in: folder), numbered(0..<40_000))
        XCTAssertNil(TellAudioSpool.readManifest(in: folder)?.gaps)
        XCTAssertEqual(companion.meetings.first?.transcript.map(\.text), ["Letzter Satz"])
    }

    func testManyPausesKeepOrderEvenWhenTheyAreShortOrTheClockGoesBack() async throws {
        let dir = try makeTempDir()
        let recorder = makeRecorder(dir, makeCompanion(in: dir))
        recorder.startMeeting()
        var said = 0
        for pause in [0.2, 45, -120, 0, 3_600] as [TimeInterval] {
            speak(said..<(said + 16_000), into: recorder)
            said += 16_000
            XCTAssertTrue(recorder.pauseMeeting())
            clock += pause
            XCTAssertTrue(recorder.resumeMeeting())
        }
        speak(said..<(said + 16_000), into: recorder)
        said += 16_000
        let stopped = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped)

        let folder = try folder(of: saved, in: dir)
        XCTAssertEqual(try pcm(in: folder), numbered(0..<said))
        XCTAssertEqual(saved.markers.map(\.label), (0..<5).flatMap { _ in ["Pausiert", "Fortgesetzt"] })
        let marks = saved.markers.map(\.offsetSeconds)
        XCTAssertTrue(zip(marks, marks.dropFirst()).allSatisfy { $0 < $1 }, "\(marks)")
        let starts = try XCTUnwrap(TellAudioSpool.readManifest(in: folder)).segments.compactMap(\.offsetSeconds)
        XCTAssertEqual(starts.count, 6)
        for (start, resume) in zip(starts.dropFirst(), saved.markers.filter { $0.kind == .resumed }) {
            XCTAssertEqual(start, resume.offsetSeconds, accuracy: 0.001, "speech after a pause begins at its „Fortgesetzt“")
        }
    }

    func testOnlyTheUserEndsAPause() throws {
        let dir = try makeTempDir()
        let recorder = makeRecorder(dir, makeCompanion(in: dir))
        recorder.startMeeting()
        recorder.pauseMeeting()
        let events: [AudioSystemEvent] = [
            .interruptionBegan, .interruptionEnded(shouldResume: true), .mediaServicesReset,
            .routeOldDeviceUnavailable(lostInput: true), .routeNewDeviceAvailable,
        ]
        for event in events {
            recorder.handleAudioSystemEvent(event)
            XCTAssertTrue(recorder.isPaused, "\(event)")
        }
        XCTAssertEqual(audio.startMeetingTapCount, 1)
        XCTAssertEqual(recorder.markers.map(\.label), ["Pausiert"])

        // A call while recording stays an interruption and is not turned into a pause.
        recorder.resumeMeeting()
        recorder.handleAudioSystemEvent(.interruptionBegan)
        XCTAssertTrue(recorder.isInterrupted)
        recorder.handleAudioSystemEvent(.interruptionEnded(shouldResume: true))
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(recorder.markers.suffix(2).map(\.label), ["Unterbrochen (Anruf/Siri)", "Fortgesetzt"])
    }

    /// The call begins between the tap on „Pause“ and its intent: the user's pause still holds.
    func testAPauseThatArrivesDuringACallIsNotEndedByTheCall() async throws {
        let dir = try makeTempDir()
        let recorder = makeRecorder(dir, makeCompanion(in: dir))
        let idle = await recorder.handleSystemCommand(.pauseMeeting)
        XCTAssertEqual(idle?.message, "Aufnahme konnte nicht pausiert werden.", "nothing is recording")

        recorder.startMeeting()
        speak(0..<24_000, into: recorder)
        recorder.handleAudioSystemEvent(.interruptionBegan)
        XCTAssertTrue(recorder.isInterrupted)
        clock += 20
        await send(.pauseMeeting, to: recorder)
        XCTAssertTrue(recorder.isPaused)
        XCTAssertTrue(audio.isSessionReleased)
        XCTAssertEqual(recorder.elapsedSeconds, 1.5, accuracy: 0.001, "the call already stopped the recording")
        XCTAssertEqual(activity.states.last?.stage, .paused)
        await send(.pauseMeeting, to: recorder) // a double tap

        clock += 40
        XCTAssertFalse(recorder.handleInterruptionEnded(shouldResume: true))
        XCTAssertTrue(recorder.isPaused)
        XCTAssertEqual(audio.startMeetingTapCount, 1, "the microphone stays closed")
        XCTAssertEqual(recorder.markers.map(\.label), ["Unterbrochen (Anruf/Siri)", "Pausiert"])

        await send(.resumeMeeting, to: recorder)
        speak(24_000..<40_000, into: recorder)
        let stopped = await recorder.stopMeeting()
        let saved = try XCTUnwrap(stopped)
        XCTAssertEqual(try pcm(in: folder(of: saved, in: dir)), numbered(0..<40_000))
        XCTAssertEqual(try XCTUnwrap(saved.recordedDuration), 2.5, accuracy: 0.001)
    }

    /// A busy disk still has the last second queued when the recording already goes on.
    func testAudioQueuedBeforeAPauseOrACallNeverMixesWithWhatFollows() async throws {
        for isCall in [false, true] {
            let dir = try makeTempDir()
            let recorder = makeRecorder(dir, makeCompanion(in: dir))
            recorder.startMeeting()
            recorder.suspendSpoolQueueForTesting()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { recorder.resumeSpoolQueueForTesting() }
            try audio.deliver(numbered(0..<16_000)) // the clock lags: only the audio says it is 1 s
            if isCall {
                recorder.handleInterruptionBegan()
                clock += 60
                XCTAssertTrue(recorder.handleInterruptionEnded(shouldResume: true))
            } else {
                XCTAssertTrue(recorder.pauseMeeting())
                XCTAssertEqual(try XCTUnwrap(recorder.markers.last).offsetSeconds, 1, accuracy: 0.001, "after what was said")
                clock += 60
                XCTAssertTrue(recorder.resumeMeeting())
            }
            try audio.deliver(numbered(16_000..<32_000))
            recorder.ingestSamplesForTesting([]) // the disk catches up while the meeting still records
            clock += 1
            let stopped = await recorder.stopMeeting()
            let saved = try XCTUnwrap(stopped)

            let folder = try folder(of: saved, in: dir)
            XCTAssertEqual(try pcm(in: folder), numbered(0..<32_000), "call: \(isCall)")
            try assertOneMinuteJump(XCTUnwrap(TellAudioSpool.readManifest(in: folder)))
        }
    }

    func testTheBridgeAlignsTheTimelineBeforeItTakesNewAudio() throws {
        let dir = try makeTempDir().appendingPathComponent("m-resume", isDirectory: true)
        let bridge = TellMeetingRecorder.AudioTapBridge(ringBuffer: TellAudioRingBuffer())
        audio.onKeepaliveAudioBuffer = { buffer, _ in bridge.receivePCMBuffer(buffer) }
        let spool = TellAudioSpool(directory: dir, minFreeBytes: 0)
        _ = bridge.begin(spool, keepingPreRoll: false)
        bridge.suspendSpoolQueueForTesting()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { bridge.resumeSpoolQueueForTesting() }
        try audio.deliver(numbered(0..<16_000))
        bridge.setIdle()
        _ = bridge.flushInterrupted(spool)
        bridge.resumePersisting(spool, alignToWallClockSeconds: 60)
        try audio.deliver(numbered(16_000..<32_000))
        bridge.drainSpoolQueueForTesting() // the disk catches up while the meeting still records
        bridge.setIdle()
        bridge.drainSpoolQueueForTesting()
        _ = try spool.finalize()

        XCTAssertEqual(try pcm(in: dir), numbered(0..<32_000))
        try assertOneMinuteJump(spool.currentManifest)
    }

    func testThePauseIntentWaitsUntilTheLockScreenShowsIt() async throws {
        let dir = try makeTempDir()
        let recorder = makeRecorder(dir, makeCompanion(in: dir))
        recorder.startMeeting()
        activity.deliveryDelay = .milliseconds(300)
        await send(.pauseMeeting, to: recorder)
        XCTAssertEqual(activity.shownStages.last, .paused)
        await send(.resumeMeeting, to: recorder)
        XCTAssertEqual(activity.shownStages.last, .recording)
    }

    func testResumeWithoutAMicrophoneStaysPausedAndCanBeTriedAgain() async throws {
        let dir = try makeTempDir()
        let recorder = makeRecorder(dir, makeCompanion(in: dir))
        recorder.startMeeting()
        await send(.pauseMeeting, to: recorder)
        audio.failsToStart = true
        let failure = await recorder.handleSystemCommand(.resumeMeeting)
        XCTAssertEqual(failure?.message, "Aufnahme konnte nicht fortgesetzt werden.")
        XCTAssertTrue(recorder.isPaused)
        XCTAssertEqual(recorder.markers.count, 1)

        audio.failsToStart = false
        await send(.startMeeting, to: recorder) // „Aufnehmen“ on the Home Screen
        XCTAssertTrue(recorder.isRecording)
        XCTAssertNil(recorder.lastError)
        XCTAssertEqual(recorder.markers.map(\.label), ["Pausiert", "Fortgesetzt"])
    }

    func testLockScreenTimerStandsStillAndNeverNamesTheCustomer() async throws {
        let dir = try makeTempDir()
        let recorder = makeRecorder(dir, makeCompanion(in: dir))
        recorder.isLocalOnly = true
        recorder.localLabel = "Testkunde"
        recorder.startMeeting()
        clock += 60
        await send(.pauseMeeting, to: recorder)
        let paused = try XCTUnwrap(activity.states.last)
        XCTAssertEqual(paused.stage, .paused)
        XCTAssertEqual(try XCTUnwrap(paused.pausedAt).timeIntervalSince(paused.startedAt), 60, accuracy: 0.001)
        XCTAssertEqual(paused.title, "Pausiert")

        // Another update in the pause does not move the timer.
        clock += 240
        recorder.lockActiveMeeting()
        XCTAssertEqual(activity.states.last, paused)

        await send(.resumeMeeting, to: recorder)
        clock += 5
        recorder.addMarker()
        let running = try XCTUnwrap(activity.states.last)
        XCTAssertEqual(running.stage, .recording)
        XCTAssertNil(running.pausedAt)
        XCTAssertEqual(running.markerCount, 1, "a pause is no marker the user set")
        XCTAssertEqual(clock.timeIntervalSince(running.startedAt), 65, accuracy: 0.001)

        XCTAssertEqual(activity.labels, [])
        for state in activity.states {
            let visible = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
                + state.title + TellMeetingActivityAttributes.headline(of: state)
            XCTAssertFalse(visible.contains("Testkunde"))
        }
    }

    func testKillInAPauseRecoversTheMeetingWithoutAnInventedGap() async throws {
        let dir = try makeTempDir()
        let recorder = makeRecorder(dir, makeCompanion(in: dir))
        recorder.isLocalOnly = true
        recorder.localLabel = "POINT"
        recorder.startMeeting()
        let id = try XCTUnwrap(recorder.activeMeetingID)
        speak(0..<40_000, into: recorder)
        recorder.pauseMeeting()
        await recorder.interruptionFlush?.value
        clock += 900
        recorder.forceEmergencyStop(reason: "killed in the pause")

        let relaunched = makeCompanion(in: dir)
        relaunched.reloadAll()
        let next = makeRecorder(dir, relaunched) { _ in "Vor der Pause" }
        XCTAssertEqual(next.cleanupOrphanedStateOnLaunch(), 1)
        await worker.waitUntilIdle()

        let recovered = try XCTUnwrap(relaunched.meetings.first { $0.id == id })
        XCTAssertEqual(try XCTUnwrap(recovered.duration), 2.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(recovered.recordedDuration), 2.5, accuracy: 0.001)
        XCTAssertEqual(recovered.markers.map(\.label), ["Pausiert"])
        XCTAssertEqual(recovered.transcript.map(\.text), ["Vor der Pause"])
        XCTAssertTrue(recovered.isLocalOnly)
        XCTAssertEqual(recovered.localLabel, "POINT")
        let folder = try folder(of: recovered, in: dir)
        XCTAssertEqual(try pcm(in: folder), numbered(0..<40_000))
        XCTAssertNil(TellAudioSpool.readManifest(in: folder)?.gaps)
    }

    func testWarmSessionKeepsItsMicrophoneInAPause() throws {
        let dir = try makeTempDir()
        let recorder = makeRecorder(dir, makeCompanion(in: dir), warm: true)
        recorder.startMeeting()
        recorder.pauseMeeting()
        XCTAssertFalse(audio.isSessionReleased, "the warm session still owns the audio session")
    }

    // MARK: - Helpers

    private func makeCompanion(in dir: URL) -> TellCompanionStore {
        TellCompanionStore(
            historyStore: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
            meetingStore: TellMeetingStore(directory: dir),
            glossaryStore: TellGlossaryStore(directory: dir),
            snippetStore: TellSnippetStore(directory: dir),
            sync: TellSyncController(directory: dir.appendingPathComponent("sync", isDirectory: true))
        )
    }

    private func makeRecorder(
        _ dir: URL,
        _ companion: TellCompanionStore,
        warm: Bool = false,
        transcribe: (@Sendable (URL) async -> String?)? = nil
    ) -> TellMeetingRecorder {
        TellMeetingRecorder(
            audio: audio,
            companion: companion,
            activity: activity,
            recordingsRoot: dir.appendingPathComponent("MeetingsAudio", isDirectory: true),
            now: { self.clock },
            isWarmKeepaliveActive: { warm },
            isInBackground: { false },
            isLowPowerMode: { true }, // no automatic summary
            transcribeChunk: transcribe,
            transcriptionWorker: worker
        )
    }

    /// Numbered samples, so a lost, doubled or foreign one breaks the sequence. The clock runs along.
    private func speak(_ range: Range<Int>, into recorder: TellMeetingRecorder) {
        recorder.ingestSamplesForTesting(numbered(range))
        clock += TimeInterval(range.count) / 16_000
    }

    private func numbered(_ range: Range<Int>) -> [Int16] {
        range.map { Int16(truncatingIfNeeded: $0) }
    }

    /// One second of audio, 59 seconds without, one second of audio, each in its own chunk.
    private func assertOneMinuteJump(_ manifest: TellAudioSpool.Manifest, line: UInt = #line) throws {
        XCTAssertEqual(manifest.segments.map(\.sampleCount), [16_000, 16_000], line: line)
        XCTAssertEqual(manifest.segments.compactMap(\.offsetSeconds), [0, 60], line: line)
        XCTAssertEqual(manifest.gaps, [.init(atSeconds: 1, seconds: 59, reason: .interruption)], line: line)
    }

    private func send(_ command: TellMeetingSystemCommand, to recorder: TellMeetingRecorder) async {
        let failure = await recorder.handleSystemCommand(command)
        XCTAssertNil(failure)
    }

    private func folder(of meeting: TellMeeting, in dir: URL) throws -> URL {
        dir.appendingPathComponent("MeetingsAudio", isDirectory: true)
            .appendingPathComponent(try XCTUnwrap(meeting.audioDirectoryName), isDirectory: true)
    }

    private func pcm(in folder: URL) throws -> [Int16] {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return try TellAudioSpool.orderedAudioURLs(files.filter { $0.pathExtension == "wav" }).flatMap { url in
            try Data(contentsOf: url).dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        }
    }
}

@MainActor
private final class PauseAudio: AudioManaging {
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    var onKeepaliveAudioBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?
    var failsToStart = false
    var startMeetingTapCount = 0
    var isSessionReleased = false

    func requestPermission() async -> Bool { true }
    func startKeepalive() throws { isKeepaliveRunning = true }
    func stopKeepalive() { isKeepaliveRunning = false }
    func deactivateSession() { isSessionReleased = true }
    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        throw CocoaError(.featureUnsupported)
    }

    func startMeetingTap(
        microphone: MicrophoneChoice,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws {
        if failsToStart { throw CocoaError(.featureUnsupported) }
        startMeetingTapCount += 1
        onKeepaliveAudioBuffer = onBuffer
        isKeepaliveRunning = true
    }

    func stopMeetingTap() { isKeepaliveRunning = false }

    /// A buffer from the tap's thread; one can still arrive late.
    func deliver(_ samples: [Int16]) throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = buffer.frameCapacity
        try XCTUnwrap(buffer.int16ChannelData)[0].update(from: samples, count: samples.count)
        onKeepaliveAudioBuffer?(buffer, AVAudioTime(sampleTime: 0, atRate: 16_000))
    }
}

/// Keeps what the Lock Screen would show.
@MainActor
private final class PauseActivity: TellMeetingActivityManaging {
    var states: [TellMeetingActivityAttributes.ContentState] = []
    var labels: [String] = []
    var finishCalls = 0
    /// What iOS has put on screen: each update arrives after `deliveryDelay`, in order.
    var shownStages: [TellMeetingActivityAttributes.Stage] = []
    var deliveryDelay = Duration.zero
    private var delivery: Task<Void, Never>?

    func flushPendingUpdates() async { await delivery?.value }

    func showWarmReady(expiresAt: Date, isLocalOnly: Bool, localLabel: String?) {}
    func endWarmReady() {}
    func startMeeting(meetingID: String, startedAt: Date, includedPreRollSeconds: Int, isLocalOnly: Bool, localLabel: String?) {
        if let localLabel { labels.append(localLabel) }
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
        if let localLabel { labels.append(localLabel) }
        states.append(TellMeetingActivityAttributes.lockScreenState(
            stage: stage, startedAt: startedAt, pausedAt: pausedAt, includedPreRollSeconds: includedPreRollSeconds,
            markerCount: markerCount, isLocalOnly: isLocalOnly,
            statusText: TellMeetingLiveActivityCoordinator.safeStatus(statusText, for: stage)
        ))
        delivery = Task { [previous = delivery, deliveryDelay] in
            await previous?.value
            try? await Task.sleep(for: deliveryDelay)
            shownStages.append(stage)
        }
    }
    func finishMeeting(startedAt: Date, includedPreRollSeconds: Int, markerCount: Int, isLocalOnly: Bool, localLabel: String?) {
        finishCalls += 1
    }
    func endImmediately() {}
}
