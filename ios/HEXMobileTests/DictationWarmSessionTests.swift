import AppIntents
import AVFAudio
import Speech
import UIKit
import XCTest
@testable import Tell

@MainActor
final class DictationWarmSessionTests: DictationControllerTestCase {
    func testWarmReadyCompletionStageAndBackgroundControlIntentAreWired() {
        // Build 37 D1: the Live Activity can show the „Fertig · Tastatur öffnen“ completion stage.
        let state = HexDictationActivityAttributes.ContentState(
            stage: .readyToPaste,
            startedAt: Date(),
            subtitle: "Fertig · Tastatur öffnen"
        )
        XCTAssertEqual(state.displayedStage(isStale: false), .readyToPaste)
        XCTAssertTrue(state.showsReadyToPaste(isStale: false))
        XCTAssertFalse(state.showsCopied(isStale: false))
        XCTAssertFalse(state.showsRecordingControls(isStale: false))
        // Build 37 D1: the already-transcribing keyboard keeps a short finish buffer alive.
        XCTAssertGreaterThan(KeyboardSelfDictation.transcriptionFinishBuffer, 0)

        func requireBackgroundAudioIntent<T: AudioRecordingIntent & LiveActivityIntent>(_: T.Type) {}
        requireBackgroundAudioIntent(ToggleHexControlIntent.self)
    }

    func testWarmRecordingStartsSynchronouslyWithoutAskingPermissionAgain() async throws {
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        let bridge = KeyboardBridge(defaults: defaults)
        let controller = DictationController(audio: audio, keyboardBridge: bridge,
            transcriber: transcriber, transcriberFactory: { transcriber }, autoPrepareOnInit: false, recordings: .forTest())
        controller.prepareModel()
        try await waitUntil { controller.preparationTask == nil }
        controller.selectWarmDuration(.fifteenMinutes)
        try await waitUntil { controller.keyboardSessionEnabled && audio.isKeepaliveRunning }
        let requests = audio.permissionRequests
        audio.onBeginCapture = { [weak controller] in
            controller?.publishKeyboardSnapshot()
            XCTAssertEqual(bridge.snapshot().state, .starting)
            XCTAssertTrue(bridge.snapshot().isAvailable)
        }
        controller.startRecording(keyboardJobID: "warm")
        XCTAssertEqual(controller.phase, .recording)
        XCTAssertEqual(bridge.snapshot().state, .recording)
        XCTAssertEqual(audio.permissionRequests, requests)
        controller.cancelCurrentJob()
        controller.endWarmSession()
    }

    func testFocusBatterySafety() async throws {
        for (charging, lowPower, expected) in [(false, false, false), (true, false, true), (true, true, false)] {
            let audio = FakeAudioManager()
            let transcriber = ControlledTranscriber()
            var batteryChecked = false
            let controller = DictationController(audio: audio, keyboardBridge: KeyboardBridge(defaults: defaults),
                transcriber: transcriber, transcriberFactory: { transcriber }, autoPrepareOnInit: false,
                recordings: .forTest(), batterySafety: { batteryChecked = true; return (0.15, charging, lowPower) })
            controller.prepareModel()
            try await waitUntil { controller.preparationTask == nil }
            controller.selectWarmDuration(.focus)
            try await waitUntil { batteryChecked && controller.keyboardSessionEnabled == expected }
            XCTAssertEqual(controller.keyboardSessionEnabled, expected)
            if expected { XCTAssertEqual(controller.keyboardSessionDisplayRemaining, "Fokus") }
            controller.endWarmSession()
        }
    }

    /// Build 36: „Tell bereit halten“ via `WarmHexKeyboardIntent` starts the mandatory Live
    /// Activity (even when the idle Warm-Ready Activity is opted out), uses the 15-minute
    /// default inactivity timeout, extends it on every dictation and ends by itself afterwards.
    func testWarmIntentKeepsLiveActivityAndEndsAfterFifteenMinuteTimeout() async throws {
        let audio = FakeAudioManager()
        let transcriber = ControlledTranscriber()
        let bridge = KeyboardBridge(defaults: defaults)
        XCTAssertTrue(KeyboardBridge.defaultShowWarmLiveActivity, "Warm-Ready Live Activity is visible by default")
        XCTAssertTrue(bridge.showWarmLiveActivity, "idle Warm-Ready Live Activity is visible by default")
        let spy = WarmSessionLiveActivitySpy()
        var now: TimeInterval = 10_000
        let controller = DictationController(
            audio: audio,
            keyboardBridge: bridge,
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            now: { now },
            autoPrepareOnInit: false,
            recordings: .forTest(),
            liveActivity: spy
        )
        controller.prepareModel()
        try await waitUntil { controller.preparationTask == nil }
        addTeardownBlock { @MainActor in
            controller.cancelCurrentJob()
            controller.endWarmSession()
        }

        let result = await controller.performSystemCommand(.warmSession)
        XCTAssertEqual(result, "")
        XCTAssertEqual(controller.warmDuration, .fifteenMinutes)
        XCTAssertTrue(controller.keyboardSessionEnabled)
        XCTAssertTrue(audio.isKeepaliveRunning)
        XCTAssertEqual(controller.warmSession.expiresAt, now + 900, accuracy: 0.1)
        XCTAssertTrue(controller.showsWarmReadyLiveActivity, "Apple requires the Live Activity for background audio")
        XCTAssertEqual(spy.stage, .warmReady)
        XCTAssertTrue(spy.calls.contains(.showWarmReady))

        // Every dictation extends the inactivity timeout from its start.
        now += 600
        controller.startRecording(keyboardJobID: "warm-timeout")
        XCTAssertEqual(controller.phase, .recording)
        XCTAssertEqual(controller.warmSession.expiresAt, now + 900, accuracy: 0.1)
        controller.cancelCurrentJob()
        XCTAssertTrue(controller.keyboardSessionEnabled)
        XCTAssertTrue(audio.isKeepaliveRunning)

        // After the timeout the warm session ends on its own: no keepalive, no Live Activity.
        now += 901
        try await waitUntil(seconds: 3) { !controller.keyboardSessionEnabled }
        XCTAssertFalse(audio.isKeepaliveRunning)
        XCTAssertFalse(controller.showsWarmReadyLiveActivity)
        XCTAssertNil(spy.stage)
    }
}

@MainActor
private final class WarmSessionLiveActivitySpy: DictationLiveActivityManaging {
    enum Call: Equatable {
        case startRecording, markTranscribing, finishCopied, finishReadyToPaste, showWarmReady, endWarmReady, endImmediately
    }

    var calls: [Call] = []
    private(set) var stage: HexDictationActivityAttributes.Stage?
    private var isWarm = false
    var showsWarmReady: Bool { isWarm }

    func startRecording(startedAt: Date) {
        calls.append(.startRecording)
        stage = .recording
    }

    func markTranscribing(startedAt: Date) {
        calls.append(.markTranscribing)
        if stage == .recording { stage = .transcribing }
    }

    func finishCopied() {
        calls.append(.finishCopied)
        stage = isWarm ? .warmReady : nil
    }

    func finishReadyToPaste() {
        calls.append(.finishReadyToPaste)
        stage = .readyToPaste
    }

    func showWarmReady(expiresAt: Date?) {
        calls.append(.showWarmReady)
        isWarm = true
        if stage == nil || stage == .warmReady { stage = .warmReady }
    }

    func endWarmReady() {
        calls.append(.endWarmReady)
        isWarm = false
        if stage == .warmReady { stage = nil }
    }

    func endImmediately() {
        calls.append(.endImmediately)
        stage = isWarm ? .warmReady : nil
    }
}
