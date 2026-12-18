import AVFAudio
import Speech
import UIKit
import XCTest
@testable import Tell

@MainActor
final class DictationHandoffTests: DictationControllerTestCase {
    func testAcceptedJobDeliversTranscriptEvenWhenWarmSessionCloses() async throws {
        let now = 2_000.0
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        await transcriber.armSuspension()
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

        controller.setWarmDuration(.off)
        controller.handleKeyboardLaunch(
            .startRecording(jobID: "one-shot-job", requestedAt: now, style: .casual)
        )
        try await waitUntil { controller.phase == .recording }
        XCTAssertEqual(controller.phase, .recording)

        // Finishing capture in one-shot mode immediately releases the mic while transcription completes.
        controller.finishRecording()
        XCTAssertEqual(controller.phase, .transcribing)
        XCTAssertFalse(controller.keyboardSessionEnabled)
        XCTAssertGreaterThan(audio.deactivateCount, 0)
        await fulfillment(of: [transcriber.suspended], timeout: 1)

        await transcriber.resumeSuspended(with: "Um, ship it tonight.")
        try await waitUntil { controller.phase == .ready }

        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(controller.transcript, "ship it tonight")
        let snap = bridge.snapshot()
        XCTAssertTrue(snap.hasDeliverableResult(at: now + 1))
        XCTAssertEqual(snap.transcript, "ship it tonight")
    }

    /// TestFlight build 56's sequence from Hex's side: the keyboard couldn't dictate by itself
    /// and handed the dictation to Hex, you swiped back and tapped Done in the keyboard. Done
    /// reaches Hex in One shot as in a warm session (One shot never read it, so the recording
    /// ran to its limit), Hex heartbeats the job until its text is in, so the keyboard never
    /// takes it for over, and the text stays on offer after its time to go in by itself.
    func testAKeyboardHandoffFinishedFromTheKeyboardDeliversItsTextInEitherMode() async throws {
        for duration in [WarmSessionDuration.off, .fifteenMinutes] {
            var now = 7_000.0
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
            controller.setWarmDuration(duration)
            await transcriber.armSuspension()

            let job = "handoff-\(duration.rawValue)"
            controller.handleKeyboardLaunch(.startRecording(jobID: job, requestedAt: now, style: .polished))
            try await waitUntil { controller.phase == .recording }
            XCTAssertEqual(controller.phase, .recording, "\(duration)")
            XCTAssertEqual(bridge.snapshot().jobID, job)

            // Back in the app: only the keyboard's command tells Hex to stop.
            now += 2
            bridge.send(.stop, jobID: job, sentAt: now)
            try await waitUntil { controller.phase == .transcribing }
            XCTAssertEqual(controller.phase, .transcribing, "\(duration): Done reached Hex")

            now += 4
            try await waitUntil { bridge.snapshot().heartbeat == now }
            let waiting = bridge.snapshot()
            XCTAssertEqual(waiting.state, .transcribing)
            XCTAssertFalse(waiting.isOrphanedJob(at: now), "\(duration): the transcription heartbeats")

            await transcriber.resumeSuspended(with: "ship it tonight")
            try await waitUntil { controller.phase == .ready }
            XCTAssertEqual(controller.phase, .ready)
            let done = bridge.snapshot()
            XCTAssertTrue(done.hasDeliverableResult(at: now), "\(duration)")
            XCTAssertEqual(done.transcript, controller.transcript)

            now += 40
            controller.processPendingKeyboardCommandForTesting()
            XCTAssertFalse(bridge.snapshot().hasDeliverableResult(at: now))
            XCTAssertTrue(bridge.snapshot().hasOfferableResult(at: now), "\(duration): offered as Paste dictation")
            now += KeyboardSnapshot.resultOfferWindow
            controller.processPendingKeyboardCommandForTesting()
            XCTAssertNil(bridge.snapshot().transcript, "\(duration): not kept past the offer")
            controller.endWarmSession()
        }
    }

    func testColdSystemIntentRecordsBeforeModelReadyThenDeliversAndWarms() async throws {
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        let preparation = await transcriber.holdPreparation()
        let bridge = KeyboardBridge(defaults: defaults)
        bridge.recordKeyboardShown(at: Date().timeIntervalSince1970)
        let controller = DictationController(audio: audio, keyboardBridge: bridge,
            transcriber: transcriber, transcriberFactory: { transcriber }, autoPrepareOnInit: false, recordings: .forTest())
        controller.setWarmDuration(.fifteenMinutes)
        _ = await controller.performSystemCommand(.toggleDictation)
        XCTAssertEqual(controller.phase, .recording)
        XCTAssertFalse(controller.isModelReady)
        XCTAssertNotNil(bridge.snapshot().jobID)
        XCTAssertEqual(audio.captureMicrophones.last, .iPhone)
        preparation.finish()
        _ = await controller.performSystemCommand(.toggleDictation)
        XCTAssertTrue(controller.isModelReady)
        XCTAssertEqual(bridge.snapshot().transcript, "Ship the build.")
        XCTAssertTrue(controller.keyboardSessionEnabled)
        XCTAssertTrue(audio.isKeepaliveRunning)
        controller.endWarmSession()
    }

    func testSystemIntentStopsDuringOpeningBeforePermissionReturns() async throws {
        for command in [HexSystemCommand.toggleDictation, .stopDictation] {
            let audio = FakeAudioManager()
            audio.holdsPermission = true
            let transcriber = ControlledTranscriber()
            let controller = DictationController(audio: audio, keyboardBridge: KeyboardBridge(defaults: defaults),
                transcriber: transcriber, transcriberFactory: { transcriber }, autoPrepareOnInit: false, recordings: .forTest())
            controller.setWarmDuration(.off)
            let start = Task { await controller.performSystemCommand(.toggleDictation) }
            try await waitUntil { audio.permissionRequests == 1 }
            XCTAssertEqual(controller.phase, .requestingPermission)
            let stop = await controller.performSystemCommand(command)
            XCTAssertEqual(stop, "")
            audio.answerPermission()
            _ = await start.value
            try await waitUntil { controller.phase != .requestingPermission }
            XCTAssertTrue(audio.createdCaptures.isEmpty)
            XCTAssertEqual(controller.phase, .ready)
        }
    }

    func testAudioFirstPreparationWatchdogAllowsFreshDictation() async throws {
        let audio = FakeAudioManager()
        let stuck = SilentTranscriber()
        let working = ControlledTranscriber()
        var factory: [any LocalTranscribing] = [stuck, working]
        let controller = DictationController(audio: audio, keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: working, transcriberFactory: { factory.removeFirst() }, autoPrepareOnInit: false, recordings: .forTest())
        controller.setWarmDuration(.off)
        controller.preparationLimits = (.milliseconds(600), .milliseconds(600))
        _ = await controller.performSystemCommand(.toggleDictation)
        XCTAssertEqual(controller.phase, .recording)
        try await waitUntil { controller.preparationTask == nil }
        XCTAssertEqual(controller.phase, .recording)
        XCTAssertFalse(controller.isModelReady)
        let failed = await controller.performSystemCommand(.stopDictation)
        XCTAssertEqual(failed, "")
        XCTAssertEqual(factory.count, 1)
        _ = await controller.performSystemCommand(.toggleDictation)
        let retried = await controller.performSystemCommand(.stopDictation)
        XCTAssertEqual(retried, "Ship the build.")
        XCTAssertTrue(factory.isEmpty)
    }

    func testAudioFirstStopTimesOutModelPreparationAndAllowsRetry() async throws {
        let audio = FakeAudioManager()
        let stuck = SilentTranscriber()
        let working = ControlledTranscriber()
        var factory: [any LocalTranscribing] = [stuck, working]
        let controller = DictationController(audio: audio, keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: working, transcriberFactory: { factory.removeFirst() }, autoPrepareOnInit: false, recordings: .forTest())
        controller.setWarmDuration(.off)
        _ = await controller.performSystemCommand(.toggleDictation)
        XCTAssertEqual(controller.phase, .recording)
        let failed = await controller.performSystemCommand(.stopDictation)
        XCTAssertEqual(failed, "")
        XCTAssertNil(controller.preparationTask)
        XCTAssertFalse(controller.isModelReady)
        _ = await controller.performSystemCommand(.toggleDictation)
        let retried = await controller.performSystemCommand(.stopDictation)
        XCTAssertEqual(retried, "Ship the build.")
        XCTAssertTrue(factory.isEmpty)
    }

    func testSystemStopReturnsOnlyItsOwnGeneration() async throws {
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        await transcriber.setCannedOutput("eins")
        let controller = DictationController(audio: audio, keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: transcriber, transcriberFactory: { transcriber }, autoPrepareOnInit: false, recordings: .forTest())
        controller.setWarmDuration(.off)
        _ = await controller.performSystemCommand(.toggleDictation)
        let first = await controller.performSystemCommand(.stopDictation)
        XCTAssertFalse(first?.isEmpty ?? true)
        audio.nextCaptureDuration = 0.01
        _ = await controller.performSystemCommand(.toggleDictation)
        let second = await controller.performSystemCommand(.toggleDictation)
        XCTAssertEqual(second, "")
        XCTAssertEqual(controller.transcript, first, "history may keep A but the intent must not return it")
        let idleStop = await controller.performSystemCommand(.stopDictation)
        XCTAssertEqual(idleStop, "")
    }

    func testIntentResultIsBoundToStartDocumentAndHiddenKeyboardExpiresAutoInsert() async throws {
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        let bridge = KeyboardBridge(defaults: defaults)
        let original = UUID()
        let other = UUID()
        let controller = DictationController(audio: audio, keyboardBridge: bridge,
            transcriber: transcriber, transcriberFactory: { transcriber }, autoPrepareOnInit: false, recordings: .forTest())
        controller.setWarmDuration(.off)
        bridge.recordKeyboardShown(at: Date().timeIntervalSince1970, document: original)
        _ = await controller.performSystemCommand(.toggleDictation)
        bridge.recordKeyboardShown(at: Date().timeIntervalSince1970, document: other)
        _ = await controller.performSystemCommand(.stopDictation)
        let result = bridge.snapshot()
        let time = Date().timeIntervalSince1970
        XCTAssertEqual(result.targetDocument, original)
        XCTAssertTrue(result.canAutoInsert(in: original, at: time))
        XCTAssertFalse(result.canAutoInsert(in: other, at: time))
        XCTAssertFalse(result.canAutoInsert(in: nil, at: time))
        XCTAssertTrue(result.hasOfferableResult(at: time))
        XCTAssertFalse(controller.copied)

        _ = await controller.performSystemCommand(.toggleDictation)
        bridge.recordKeyboardHidden(at: Date().timeIntervalSince1970)
        _ = await controller.performSystemCommand(.stopDictation)
        let hidden = bridge.snapshot()
        let later = Date().timeIntervalSince1970
        XCTAssertEqual(hidden.targetDocument, other)
        XCTAssertTrue(controller.copied)
        XCTAssertFalse(hidden.canAutoInsert(in: other, at: later))
        XCTAssertTrue(hidden.hasOfferableResult(at: later))
        controller.endWarmSession()
    }
}
