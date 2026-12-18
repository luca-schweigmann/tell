import AVFAudio
import Speech
import UIKit
import XCTest
@testable import Tell

@MainActor
final class DictationRecoveryTests: DictationControllerTestCase {
    func testNoSpeechEndsTheKeyboardDictationQuietly() async throws {
        let now = 40_000.0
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
        controller.selectWarmDuration(.fifteenMinutes)
        try await waitUntil { controller.keyboardSessionEnabled && audio.isKeepaliveRunning }

        await transcriber.failNext(with: ParakeetTranscriber.TranscriberError.emptyTranscript)
        controller.startRecording(keyboardJobID: "silent-job")
        try await waitUntil { controller.phase == .recording }
        controller.finishRecording()
        try await waitUntil { controller.phase != .transcribing }

        XCTAssertEqual(controller.phase, .ready, "no speech is not a failure")
        let snap = bridge.snapshot()
        XCTAssertEqual(snap.state, .ready)
        XCTAssertNil(snap.message)
        XCTAssertNil(snap.transcript)

        // Anything else still fails, as a sentence.
        await transcriber.failNext(with: ParakeetTranscriber.TranscriberError.notPrepared)
        controller.startRecording(keyboardJobID: "broken-job")
        try await waitUntil { controller.phase == .recording }
        controller.finishRecording()
        try await waitUntil { controller.phase != .transcribing }
        XCTAssertEqual(controller.phase, .failed("The speech model isn't ready."))
        XCTAssertEqual(bridge.snapshot().message, "The speech model isn't ready.")
    }

    /// A warm session's microphone failed for a keyboard's dictation (another app held it):
    /// Hex stays marked failed, and ignored every start the keyboard sent until it was opened,
    /// while its snapshot kept saying so to every keyboard. The failure carries when it
    /// happened, so the keyboard stops showing it, and the next Hex key is Hex's Try again.
    func testAWarmSessionsMicrophoneFailureIsRetriedFromTheKeyboard() async throws {
        var now = 52_000.0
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
        controller.selectWarmDuration(.fifteenMinutes)
        try await waitUntil { controller.keyboardSessionEnabled && audio.isKeepaliveRunning }
        XCTAssertTrue(audio.isKeepaliveRunning)

        audio.captureShouldThrow = true
        bridge.send(.start, jobID: "busy-mic", style: .polished, sentAt: now)
        try await waitUntil { if case .failed = controller.phase { true } else { false } }
        let message = "Tell couldn't start the microphone. Try again."
        XCTAssertEqual(controller.phase, .failed(message))
        let failed = bridge.snapshot()
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.message, message)
        XCTAssertEqual(failed.messageAt, now)
        XCTAssertFalse(failed.hasStaleMessage(at: now + 2))
        XCTAssertTrue(failed.hasStaleMessage(at: now + KeyboardSnapshot.messageShownFor + 1))
        XCTAssertTrue(audio.isKeepaliveRunning, "the warm session goes on")

        // The keyboard's next Hex key, with the microphone free again: Hex records.
        audio.captureShouldThrow = false
        now += 12
        bridge.send(.start, jobID: "try-again", style: .polished, sentAt: now)
        try await waitUntil { controller.phase == .recording }
        XCTAssertEqual(controller.phase, .recording)
        XCTAssertEqual(bridge.snapshot().jobID, "try-again")
        XCTAssertNil(bridge.snapshot().message)
        XCTAssertNil(bridge.snapshot().messageAt)
        controller.endWarmSession()
    }

    /// A recorder's end can arrive after Hex already tore its capture down (Cancel, or the
    /// next dictation started): it changes nothing, and the dictation running now goes on.
    func testAnEndFromATornDownCaptureChangesNothing() async throws {
        let now = 51_000.0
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
        controller.selectWarmDuration(.fifteenMinutes)
        try await waitUntil { controller.keyboardSessionEnabled && audio.isKeepaliveRunning }

        controller.startRecording(keyboardJobID: "torn-down")
        try await waitUntil { controller.phase == .recording }
        let tornDown = try XCTUnwrap(audio.createdCaptures.last)
        controller.cancelCurrentJob()
        audio.onUnexpectedCaptureEnd?(tornDown.url, false)
        try await waitUntil { controller.phase == .ready }
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertNil(bridge.snapshot().message)

        controller.startRecording(keyboardJobID: "current")
        try await waitUntil { controller.phase == .recording }
        audio.onUnexpectedCaptureEnd?(tornDown.url, false)
        audio.onUnexpectedCaptureEnd?(tornDown.url, true)
        XCTAssertEqual(controller.phase, .recording, "the current dictation keeps recording")
        XCTAssertEqual(bridge.snapshot().jobID, "current")
        controller.cancelCurrentJob()
    }
}
