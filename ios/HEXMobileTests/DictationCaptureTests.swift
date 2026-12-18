import AVFAudio
import Speech
import UIKit
import XCTest
@testable import Tell

@MainActor
final class DictationCaptureTests: DictationControllerTestCase {
    func testStaleTranscriptionAfterSessionEndCannotClobberNewerCaptureOrDeleteItsFile() async throws {
        let now = 1_000.0
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        let bridge = KeyboardBridge(defaults: defaults)

        let controller = DictationController(
            audio: audio,
            keyboardBridge: bridge,
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            now: { now },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
        controller.prepareModel()
        try await waitUntil { controller.preparationTask == nil }
        XCTAssertEqual(controller.phase, .ready)

        // Start Job A and suspend its transcription in-flight.
        await transcriber.armSuspension()
        controller.toggleWarmSession()
        try await waitUntil { controller.keyboardSessionEnabled && audio.isKeepaliveRunning }
        XCTAssertTrue(controller.keyboardSessionEnabled)

        bridge.send(.start, jobID: "job-a", style: .polished, sentAt: now)
        controller.processPendingKeyboardCommandForTesting()
        try await waitUntil { controller.phase == .recording }
        XCTAssertEqual(controller.phase, .recording)
        let firstCaptureURL = try XCTUnwrap(audio.createdCaptures.first?.url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstCaptureURL.path))

        controller.finishRecording()
        XCTAssertEqual(controller.phase, .transcribing)
        await fulfillment(of: [transcriber.suspended], timeout: 1)

        // Expire / end the warm session while Job A is still transcribing, then start a new capture Job B!
        controller.endWarmSession()
        XCTAssertFalse(controller.keyboardSessionEnabled)

        controller.startRecording(keyboardJobID: "job-b")
        try await waitUntil { controller.phase == .recording }
        XCTAssertEqual(controller.phase, .recording)
        let secondCaptureURL = try XCTUnwrap(audio.createdCaptures.last?.url)
        XCTAssertNotEqual(firstCaptureURL, secondCaptureURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondCaptureURL.path))

        // Complete stale Job A: it must clean up ONLY firstCaptureURL and leave Job B recording untouched!
        await transcriber.resumeSuspended(with: "stale transcript")
        try await waitUntil { !FileManager.default.fileExists(atPath: firstCaptureURL.path) }

        XCTAssertFalse(FileManager.default.fileExists(atPath: firstCaptureURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondCaptureURL.path))
        XCTAssertEqual(controller.phase, .recording)
        XCTAssertEqual(controller.transcript, "")

        controller.cancelCurrentJob()
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondCaptureURL.path))
    }

    func testDictationRecordsFromTheMicrophoneChosenInSettings() async throws {
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        let bridge = KeyboardBridge(defaults: defaults)
        let controller = DictationController(
            audio: audio,
            keyboardBridge: bridge,
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            now: { 1_500 },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
        controller.prepareModel()
        try await waitUntil { controller.preparationTask == nil }
        XCTAssertEqual(controller.microphone, .automatic)

        controller.startRecording(keyboardJobID: "job-a")
        try await waitUntil { controller.phase == .recording }
        XCTAssertEqual(controller.phase, .recording)
        controller.cancelCurrentJob()

        controller.setMicrophone(.bluetooth)
        XCTAssertEqual(bridge.microphone, .bluetooth, "the keyboard's capture page follows it too")
        controller.startRecording(keyboardJobID: "job-b")
        try await waitUntil { controller.phase == .recording }
        XCTAssertEqual(controller.phase, .recording)
        controller.cancelCurrentJob()

        XCTAssertEqual(audio.captureMicrophones, [.automatic, .bluetooth])
    }

    func testAudioInterruptionsAndRouteChangesNeverLeaveStuckListeningState() async throws {
        let now = 8_000.0
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        await transcriber.setCannedOutput("saved before call")
        let bridge = KeyboardBridge(defaults: defaults)

        let controller = DictationController(
            audio: audio,
            keyboardBridge: bridge,
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            now: { now },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
        controller.prepareModel()
        try await waitUntil { controller.preparationTask == nil }
        controller.toggleWarmSession()
        try await waitUntil { controller.keyboardSessionEnabled && audio.isKeepaliveRunning }

        // Long capture (>= 0.3s) interrupted by phone call saves and transcribes spoken words!
        audio.nextCaptureDuration = 2.1
        controller.startRecording(keyboardJobID: "call-job")
        try await waitUntil { controller.phase == .recording }
        XCTAssertEqual(controller.phase, .recording)

        controller.handleAudioSystemEvent(.interruptionBegan)
        try await waitUntil { controller.phase == .ready }
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(controller.transcript, "Saved before call.")
        XCTAssertNotEqual(bridge.snapshot().state, .recording)

        // Short capture (< 0.3s) interrupted cancels cleanly out of recording.
        audio.nextCaptureDuration = 0.1
        controller.startRecording(keyboardJobID: "short-call-job")
        try await waitUntil { controller.phase == .recording }
        controller.handleAudioSystemEvent(.interruptionBegan)
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertNotEqual(bridge.snapshot().state, .recording)
    }

    func testPhoneCallInterruptionPreservesSuspendedWarmSessionAndResumesAfterCall() async throws {
        var now = 20_000.0
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        await transcriber.setCannedOutput("Saved before call.")
        let bridge = KeyboardBridge(defaults: defaults)

        let controller = DictationController(
            audio: audio,
            keyboardBridge: bridge,
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            now: { now },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
        controller.prepareModel()
        try await waitUntil { controller.preparationTask == nil }
        controller.selectWarmDuration(.fifteenMinutes)
        try await waitUntil { controller.keyboardSessionEnabled && audio.isKeepaliveRunning }
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertTrue(audio.isKeepaliveRunning)

        // Start a real dictation (>= 300ms) while warm, then a phone call arrives:
        // during the call iOS rejects audio reactivation (`keepaliveShouldThrow = true`).
        audio.nextCaptureDuration = 1.8
        controller.startRecording(keyboardJobID: "call-long")
        try await waitUntil { controller.phase == .recording }
        XCTAssertEqual(controller.phase, .recording)

        let startsBeforeCall = audio.keepaliveStarts
        audio.keepaliveShouldThrow = true
        controller.handleAudioSystemEvent(.interruptionBegan)
        try await waitUntil { controller.phase == .ready }

        // Warm session MUST stay suspended (not torn down to .cold) and must not attempt keepalive.
        XCTAssertEqual(audio.keepaliveStarts, startsBeforeCall, "must not reactivate audio while suspended on a call")
        XCTAssertFalse(audio.isKeepaliveRunning)
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertTrue(controller.warmSession.isSuspendedOnInterruption)
        XCTAssertEqual(controller.transcript, "Saved before call.")

        // Route changes, mediaServicesReset, and a mid-call keyboard handoff must preserve the suspension.
        controller.handleAudioSystemEvent(.routeOldDeviceUnavailable(lostInput: false))
        controller.handleAudioSystemEvent(.routeNewDeviceAvailable)
        controller.handleAudioSystemEvent(.mediaServicesReset)
        audio.captureShouldThrow = true
        controller.handleKeyboardLaunch(.startRecording(jobID: "mid-call-handoff", requestedAt: now, style: .polished))
        try await waitUntil { controller.phase != .requestingPermission }
        audio.captureShouldThrow = false
        XCTAssertEqual(audio.keepaliveStarts, startsBeforeCall)
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertTrue(controller.warmSession.isSuspendedOnInterruption)

        // Phone call ends: resume guard fires and brings keepalive back.
        audio.keepaliveShouldThrow = false
        now += 45
        controller.handleAudioSystemEvent(.interruptionEnded(shouldResume: true))
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertFalse(controller.warmSession.isSuspendedOnInterruption)
        XCTAssertTrue(audio.isKeepaliveRunning)
        XCTAssertEqual(audio.keepaliveStarts, startsBeforeCall + 1)

        // Same invariant when interrupted during a short (< 300ms) recording via cancelCurrentJob().
        audio.nextCaptureDuration = 0.1
        controller.startRecording(keyboardJobID: "call-short")
        try await waitUntil { controller.phase == .recording }
        let startsBeforeShortCall = audio.keepaliveStarts
        audio.keepaliveShouldThrow = true
        controller.handleAudioSystemEvent(.interruptionBegan)
        XCTAssertEqual(audio.keepaliveStarts, startsBeforeShortCall)
        XCTAssertTrue(controller.warmSession.isSuspendedOnInterruption)

        // Foregrounding while a call is still active stays suspended; once audio is available
        // again, appBecameActive() recovers even if iOS dropped .interruptionEnded.
        controller.appBecameActive()
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertTrue(controller.warmSession.isSuspendedOnInterruption)
        XCTAssertFalse(audio.isKeepaliveRunning)

        audio.keepaliveShouldThrow = false
        controller.appBecameActive()
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertFalse(controller.warmSession.isSuspendedOnInterruption)
        XCTAssertTrue(audio.isKeepaliveRunning)

        // mediaServicesReset during a short warm recording restarts keepalive once (not twice).
        audio.nextCaptureDuration = 0.1
        controller.startRecording(keyboardJobID: "reset-short")
        try await waitUntil { controller.phase == .recording }
        let startsBeforeReset = audio.keepaliveStarts
        controller.handleAudioSystemEvent(.mediaServicesReset)
        XCTAssertEqual(audio.keepaliveStarts, startsBeforeReset + 1)
        XCTAssertTrue(audio.isKeepaliveRunning)
    }

    func testOutputOnlyRouteLossDoesNotAbortBuiltInMicDictation() async throws {
        // Pure helper check: AirPods A2DP output disconnect leaves built-in mic active.
        XCTAssertFalse(SystemAudioManager.didLoseAudioInput(
            previousInputs: [iPhoneMic],
            currentInputs: [iPhoneMic]
        ))
        // Empty previous inputs means no active input was lost.
        XCTAssertFalse(SystemAudioManager.didLoseAudioInput(
            previousInputs: [],
            currentInputs: [iPhoneMic]
        ))
        // Genuine input loss (AirPods HFP or wired headset mic unplugged) returns true.
        XCTAssertTrue(SystemAudioManager.didLoseAudioInput(
            previousInputs: [airPods],
            currentInputs: [iPhoneMic]
        ))
        XCTAssertTrue(SystemAudioManager.didLoseAudioInput(
            previousInputs: [wiredHeadset],
            currentInputs: [iPhoneMic]
        ))
        // Defensive fallback when iOS omits previousRoute.
        XCTAssertTrue(SystemAudioManager.didLoseAudioInput(
            previousInputs: nil,
            currentInputs: [iPhoneMic]
        ))

        let now = 25_000.0
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        await transcriber.setCannedOutput("Keep recording.")
        let bridge = KeyboardBridge(defaults: defaults)

        let controller = DictationController(
            audio: audio,
            keyboardBridge: bridge,
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            now: { now },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
        controller.prepareModel()
        try await waitUntil { controller.preparationTask == nil }

        // Active dictation on built-in mic: output-only AirPods disconnect keeps recording alive!
        audio.nextCaptureDuration = 0.15
        controller.startRecording(keyboardJobID: "airpods-out")
        try await waitUntil { controller.phase == .recording }
        XCTAssertEqual(controller.phase, .recording)

        controller.handleAudioSystemEvent(.routeOldDeviceUnavailable(lostInput: false))
        XCTAssertEqual(controller.phase, .recording, "output-only route loss must not abort built-in mic recording")

        // When the actual input microphone disconnects, short recording cancels cleanly.
        controller.handleAudioSystemEvent(.routeOldDeviceUnavailable(lostInput: true))
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertTrue(controller.transcript.isEmpty)

        // When an active input disconnects after >= 300ms, spoken audio is saved and transcribed.
        audio.nextCaptureDuration = 1.5
        controller.startRecording(keyboardJobID: "headset-out")
        try await waitUntil { controller.phase == .recording }
        XCTAssertEqual(controller.phase, .recording)
        controller.handleAudioSystemEvent(.routeOldDeviceUnavailable(lostInput: true))
        try await waitUntil { controller.phase == .ready }
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(controller.transcript, "Keep recording.")
    }

    func testMeterRecoversAfterCaptureStartsTemporarilyNotRecording() async throws {
        try await checkMeterRecovery(initiallyRecording: false)
    }

    func testMeterRecoversAfterRecordingTemporarilyStops() async throws {
        try await checkMeterRecovery(initiallyRecording: true)
    }

    private func checkMeterRecovery(initiallyRecording: Bool) async throws {
        var now = 20_000.0
        let audio = FakeAudioManager()
        audio.nextCaptureIsRecording = initiallyRecording
        let transcriber = ControlledTranscriber()
        let bridge = KeyboardBridge(defaults: defaults)
        let controller = DictationController(
            audio: audio,
            keyboardBridge: bridge,
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            now: { now },
            autoPrepareOnInit: false,
            recordings: .forTest()
        )
        controller.prepareModel()
        try await waitUntil { controller.preparationTask == nil }
        controller.startRecording(keyboardJobID: "meter-recovery")
        try await waitUntil { controller.phase == .recording }
        let capture = try XCTUnwrap(audio.createdCaptures.last)
        defer { controller.cancelCurrentJob() }

        // No completion/interruption callback: the same capture becomes available again.
        let checks = capture.readinessChecks
        capture.isRecording = false
        try await waitUntil { capture.readinessChecks > checks }
        capture.power = 0.9
        capture.currentTime = 2.4
        capture.isRecording = true
        now += 1
        try await waitUntil { bridge.snapshot().heartbeat == now }

        let db = capture.averagePowerDB()
        XCTAssertEqual(controller.phase, .recording)
        XCTAssertEqual(controller.loudnessDB, db, accuracy: 0.001)
        XCTAssertEqual(controller.audioLevel, (db + 48) / 48, accuracy: 0.001)
        XCTAssertEqual(controller.recordingDuration, 2.4)
        XCTAssertEqual(bridge.snapshot().state, .recording)
        XCTAssertEqual(bridge.snapshot().effectiveLoudnessDB, db, accuracy: 0.001)
        XCTAssertEqual(bridge.snapshot().heartbeat, now)

        // A level-only change must still get through the keyboard publication throttle.
        capture.power = 0.2
        now += 1
        try await waitUntil { bridge.snapshot().heartbeat == now }
        XCTAssertEqual(controller.loudnessDB, capture.averagePowerDB(), accuracy: 0.001)
        XCTAssertEqual(bridge.snapshot().effectiveLoudnessDB, capture.averagePowerDB(), accuracy: 0.001)

        controller.finishRecording()
        try await waitUntil { controller.phase != .transcribing }
        XCTAssertEqual(controller.transcript, "Ship the build.")
        XCTAssertEqual(controller.audioLevel, 0)
        XCTAssertEqual(bridge.snapshot().audioLevel, 0)
    }
}
