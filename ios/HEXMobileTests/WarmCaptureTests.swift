import AppIntents
import AVFAudio
import CoreML
import TellShared
import XCTest
@testable import Tell

// MARK: - Fakes

final class WarmStartSession: AudioSessionControlling {
    enum Call: Equatable {
        case category(AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)
        case active(Bool, AVAudioSession.SetActiveOptions)
    }

    var calls: [Call] = []
    var isOtherAudioPlaying = false
    var resumesDuringCategoryChange = false
    var failActivation = false
    private(set) var category = AVAudioSession.Category.soloAmbient
    private(set) var mode = AVAudioSession.Mode.default
    private(set) var categoryOptions: AVAudioSession.CategoryOptions = []
    var microphones: [Microphone] { [] }
    var currentInputs: [Microphone] { [] }

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
        calls.append(.category(category, mode, options))
        self.category = category
        self.mode = mode
        categoryOptions = options
        if resumesDuringCategoryChange { isOtherAudioPlaying = true }
    }

    func prefer(_ microphone: Microphone?) throws {}

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        calls.append(.active(active, options))
        if active && failActivation { throw CocoaError(.userCancelled) }
    }
}

@MainActor
private final class WarmStartCapture: ActiveAudioCapture {
    let url: URL
    var isRecording = true
    var currentTime: TimeInterval = 2

    init(url: URL) { self.url = url }

    func normalizedPowerLevel() -> Float { 0.5 }
    func stop() { isRecording = false }
}

@MainActor
private final class WarmStartAudio: AudioManaging {
    var isKeepaliveRunning = false
    var onSystemEvent: ((AudioSystemEvent) -> Void)?
    var onUnexpectedCaptureEnd: ((URL, Bool) -> Void)?
    var keepaliveStarts = 0
    var bluetooth = false
    func mayInvolveBluetooth() -> Bool { bluetooth }
    var musicOverBluetooth = false
    func musicPlaysOverBluetoothHere() -> Bool { musicOverBluetooth }
    var otherAudioPlaying = false
    var isOtherAudioPlaying: Bool { otherAudioPlaying || musicOverBluetooth }
    /// The permission prompt doesn't answer until `answerPermission`.
    var holdsPermission = false
    private var waiting: [CheckedContinuation<Bool, Never>] = []
    var isWaiting: Bool { !waiting.isEmpty }
    private(set) var answered = false

    func requestPermission() async -> Bool {
        guard holdsPermission else { return true }
        defer { answered = true }
        return await withCheckedContinuation { waiting.append($0) }
    }

    func answerPermission() {
        let pending = waiting
        waiting.removeAll()
        pending.forEach { $0.resume(returning: true) }
    }

    func startKeepalive() throws {
        keepaliveStarts += 1
        isKeepaliveRunning = true
    }

    func stopKeepalive() { isKeepaliveRunning = false }
    func deactivateSession() { isKeepaliveRunning = false }

    func beginCapture(at url: URL, maxDuration: TimeInterval, microphone: MicrophoneChoice) throws -> any ActiveAudioCapture {
        isKeepaliveRunning = false
        return WarmStartCapture(url: url)
    }
}

private actor WarmStartTranscriber: LocalTranscribing {
    nonisolated let engine: DictationEngine = .appleSpeech
    let languageName = "Deutsch"

    func prepare(progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void) async throws {}
    func transcribe(_ audioURL: URL) async throws -> String { "hallo welt" }
}

@MainActor
private final class WarmStartDevice {
    var reading = TellWarmTelemetry.Reading(battery: 0.80, charging: false, footprintMB: 100)
    var monitoring = false

    var device: TellWarmTelemetry.Device {
        TellWarmTelemetry.Device(
            setBatteryMonitoring: { [unowned self] on in
                let was = monitoring
                monitoring = on
                return was
            },
            read: { [unowned self] in reading }
        )
    }
}

// MARK: - Tests

@MainActor
final class TellWarmStartTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "warm.capture.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: Keyboard audio mixing

    func testKeyboardOwnsOnlyAnExistingPlayerInterruptionAndReleasesIt() throws {
        for playingAtStart in [false, true] {
            for playingNow in [false, true] {
                let session = WarmStartSession()
                let ownsPlayback = try TellAudio.takePlaybackIfNeeded(session, otherAudio: playingAtStart)
                XCTAssertEqual(ownsPlayback, playingAtStart)
                let claim: [WarmStartSession.Call] = [.category(.playback, .default, []), .active(true, [])]
                XCTAssertEqual(session.calls, playingAtStart ? claim : [])
                session.calls.removeAll()
                session.isOtherAudioPlaying = playingNow
                let result = try TellAudio.release(session, ownsPlayback: ownsPlayback)
                XCTAssertEqual(result, playingAtStart && !playingNow ? .askedToResume : .nothing)
                let release: [WarmStartSession.Call] = [.active(false, .notifyOthersOnDeactivation)]
                XCTAssertEqual(session.calls, playingAtStart ? (playingNow ? release : claim + release) : [])
            }
        }
    }

    func testPlaybackRestartingDuringReclaimIsNotInterruptedAgain() throws {
        let session = WarmStartSession()
        session.resumesDuringCategoryChange = true
        XCTAssertEqual(try TellAudio.release(session, ownsPlayback: true), .nothing)
        XCTAssertEqual(session.calls, [.category(.playback, .default, []), .active(false, .notifyOthersOnDeactivation)])
    }

    func testFailedReclaimStillReleasesThePreCaptureSession() {
        let session = WarmStartSession()
        session.failActivation = true
        XCTAssertThrowsError(try TellAudio.release(session, ownsPlayback: true)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        }
        XCTAssertEqual(session.calls, [
            .category(.playback, .default, []),
            .active(true, []),
            .active(false, .notifyOthersOnDeactivation),
        ])
    }

    private func makeController(
        audio: WarmStartAudio,
        now: @escaping () -> TimeInterval,
        device: WarmStartDevice
    ) -> DictationController {
        let transcriber = WarmStartTranscriber()
        return DictationController(
            audio: audio,
            keyboardBridge: KeyboardBridge(defaults: defaults),
            transcriber: transcriber,
            transcriberFactory: { transcriber },
            now: now,
            autoPrepareOnInit: false,
            warmTelemetry: TellWarmTelemetry(
                device: device.device,
                now: { Date(timeIntervalSince1970: now()) },
                store: defaults,
                log: { _ in }
            ),
            recordings: .forTest()
        )
    }

    /// Hex #3259: ending a warm session while its start still waits on the microphone
    /// permission left a stray keepalive running (or the session stuck opening).
    func testEndingAWarmSessionWhileItOpensLeavesNoKeepaliveBehind() async throws {
        let audio = WarmStartAudio()
        let controller = makeController(audio: audio, now: { 20_000 }, device: WarmStartDevice())
        controller.prepareModel()
        try await waitUntil { controller.phase == .ready }
        XCTAssertEqual(controller.phase, .ready)

        audio.holdsPermission = true
        controller.setWarmDuration(.fifteenMinutes)
        controller.toggleWarmSession()
        try await waitUntil { audio.isWaiting }
        XCTAssertEqual(controller.phase, .requestingPermission, "opening")

        controller.endWarmSession()
        XCTAssertEqual(controller.phase, .ready, "not stuck opening")
        audio.answerPermission()
        try await waitUntil { audio.answered }

        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertEqual(audio.keepaliveStarts, 0)
        XCTAssertFalse(audio.isKeepaliveRunning)
        XCTAssertEqual(controller.phase, .ready)
    }

    func testAutoWarmStartsOnForegroundWhenPermittedAndRespectsManualTurnOff() async throws {
        var now = 30_000.0
        var micGranted = false
        let audio = WarmStartAudio()
        let device = WarmStartDevice()
        let controller = makeController(audio: audio, now: { now }, device: device)
        controller.microphonePermissionGranted = { micGranted }
        controller.setWarmDuration(.fifteenMinutes)
        controller.prepareModel()
        try await waitUntil { controller.phase == .ready }
        XCTAssertEqual(controller.phase, .ready)

        // Without granted mic permission, opening Tell never starts keepalive or prompts.
        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertEqual(audio.keepaliveStarts, 0)

        // AirPods may be playing from another device: opening Tell leaves the microphone alone.
        micGranted = true
        audio.bluetooth = true
        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertEqual(audio.keepaliveStarts, 0)

        // Once mic permission is granted, opening Tell warms automatically.
        audio.bluetooth = false
        controller.appBecameActive()
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertEqual(audio.keepaliveStarts, 1)
        XCTAssertEqual(controller.warmSession.expiresAt, now + 900)

        // Explicitly turning warm off in foreground is respected until next background -> foreground.
        controller.endWarmSession()
        XCTAssertEqual(controller.warmSession, .cold)
        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertEqual(audio.keepaliveStarts, 1)

        // After leaving to background and returning, auto-warm activates cleanly again.
        controller.appMovedToBackground()
        now += 60
        controller.appBecameActive()
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertEqual(audio.keepaliveStarts, 2)

        // When warmDuration is .off, opening Tell stays cold.
        controller.selectWarmDuration(.off)
        controller.appMovedToBackground()
        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession, .cold)
        _ = device
    }

    /// A cold launch opens Tell before the launch has even started preparing the model:
    /// readiness then waits for it instead of staying off until the next visit.
    func testAutoWarmOnAColdLaunchWaitsForTheModelAndLeavesMusicOnAirPodsAlone() async throws {
        let audio = WarmStartAudio()
        let device = WarmStartDevice()
        let controller = makeController(audio: audio, now: { 40_000 }, device: device)
        controller.microphonePermissionGranted = { true }
        controller.setWarmDuration(.fifteenMinutes)
        XCTAssertEqual(controller.phase, .modelRequired)

        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertEqual(audio.keepaliveStarts, 0)

        controller.prepareModel()
        try await waitUntil { controller.warmSession.isWarm }
        XCTAssertEqual(audio.keepaliveStarts, 1, "readiness starts once the model is ready")

        // Build 42: music already playing (here over AirPods) is never touched by opening
        // Tell: readiness stays off until a dictation or a tap on „Jetzt bereit“.
        controller.appMovedToBackground()
        controller.endWarmSession()
        audio.bluetooth = true
        audio.musicOverBluetooth = true
        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertEqual(audio.keepaliveStarts, 1)
        controller.toggleWarmSession()
        try await waitUntil { controller.warmSession.isWarm }
        XCTAssertEqual(audio.keepaliveStarts, 2, "a tap on „Jetzt bereit“ still starts it beside the music")

        // Leaving Tell in the background never starts it later by itself.
        controller.appMovedToBackground()
        controller.endWarmSession()
        let modelAudio = WarmStartAudio()
        let model = makeController(audio: modelAudio, now: { 40_000 }, device: device)
        model.microphonePermissionGranted = { true }
        model.setWarmDuration(.fifteenMinutes)
        model.appBecameActive()
        model.appMovedToBackground()
        model.prepareModel()
        try await waitUntil { model.phase == .ready }
        XCTAssertEqual(model.warmSession, .cold)
    }

    /// Build 42: opening Tell over music or a podcast (speaker or headphones) never starts the
    /// warm keepalive, so `setCategory`/`setActive` never make the music stutter.
    func testAutoWarmNeverStartsOverOtherAudioAndResumesOnceItStops() async throws {
        let audio = WarmStartAudio()
        let device = WarmStartDevice()
        let controller = makeController(audio: audio, now: { 50_000 }, device: device)
        controller.microphonePermissionGranted = { true }
        controller.setWarmDuration(.fifteenMinutes)
        controller.prepareModel()
        try await waitUntil { controller.phase == .ready }

        audio.otherAudioPlaying = true
        controller.appMovedToBackground()
        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertEqual(audio.keepaliveStarts, 0)

        audio.otherAudioPlaying = false
        controller.appMovedToBackground()
        controller.appBecameActive()
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertEqual(audio.keepaliveStarts, 1)
        _ = device
    }

    func testLockScreenEndsAnIdleWarmSessionAtOnceAndProtectsActiveMeetings() async throws {
        let now = 40_000.0
        let audio = WarmStartAudio()
        let device = WarmStartDevice()
        let controller = makeController(audio: audio, now: { now }, device: device)
        controller.microphonePermissionGranted = { true }
        controller.setWarmDuration(.sixtyMinutes)
        controller.prepareModel()
        try await waitUntil { controller.phase == .ready }
        controller.appBecameActive()
        XCTAssertEqual(controller.warmSession.expiresAt, now + 3600)

        // Locking with an active meeting leaves the session untouched.
        controller.isMeetingRecording = { true }
        controller.deviceDidLock()
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertEqual(controller.warmSession.expiresAt, now + 3600)

        // Locking without a meeting ends the idle session at once, microphone released.
        controller.deviceDidUnlock()
        controller.isMeetingRecording = { false }
        controller.deviceDidLock()
        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertFalse(audio.isKeepaliveRunning)
        XCTAssertTrue(controller.isDeviceLocked)

        // Unlocking does not warm by itself; the next dictation cold-starts.
        controller.deviceDidUnlock()
        XCTAssertEqual(controller.warmSession, .cold)
        XCTAssertFalse(controller.isDeviceLocked)
        _ = device
    }

    func testTwoMinuteWindowRefreshesAfterEachDictationAndEndsOnLock() async throws {
        var now = 50_000.0
        let audio = WarmStartAudio()
        let device = WarmStartDevice()
        let controller = makeController(audio: audio, now: { now }, device: device)
        controller.microphonePermissionGranted = { true }
        controller.setWarmDuration(.twoMinutes)
        controller.prepareModel()
        try await waitUntil { controller.phase == .ready }
        controller.appBecameActive()
        XCTAssertTrue(controller.warmSession.isWarm)
        XCTAssertEqual(controller.warmSession.expiresAt, now + 120)

        // Locking while a dictation records leaves it alone.
        controller.startRecording()
        try await waitUntil { controller.phase == .recording }
        XCTAssertTrue(controller.capture.isBusy)
        controller.deviceDidLock()
        XCTAssertTrue(controller.warmSession.isWarm)
        controller.deviceDidUnlock()
        controller.cancelCurrentJob()
        try await waitUntil { controller.phase == .ready }

        now += 90
        controller.setWarmDuration(.twoMinutes)
        XCTAssertEqual(controller.warmSession.expiresAt, now + 120, "the window starts fresh")
        controller.deviceDidLock()
        XCTAssertEqual(controller.warmSession, .cold)
        controller.endWarmSession()
        _ = device
    }

    func testTheWarmRingBufferTakesHardwareBuffersWithoutChangingWhatItHolds() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        for i in 0..<4_800 {
            buffer.floatChannelData![0][i] = Float(sin(Double(i) * 0.05)) * 1.2
        }
        let fast = TellAudioRingBuffer(maxDurationSeconds: 0.25)
        let reference = TellAudioRingBuffer(maxDurationSeconds: 0.25)
        for _ in 0..<3 {
            fast.appendHardwareBuffer(buffer)
            reference.appendPCMBuffer(buffer)
        }
        XCTAssertEqual(fast.bufferedSampleCount, 4_000, "capped at 0.25 s")
        XCTAssertEqual(fast.snapshot(), reference.snapshot())
    }
}
