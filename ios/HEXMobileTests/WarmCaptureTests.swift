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

/// Counts the "words" (tone bursts) in each piece, numbering them across pieces in order: a
/// word cut in two would come back twice, a lost one never.
private actor BurstTranscriber {
    private var next = 1
    private(set) var calls = 0
    var failOnCall: Int?

    func failOn(_ call: Int) { failOnCall = call }

    func transcribe(_ url: URL) throws -> String {
        calls += 1
        if calls == failOnCall { throw CocoaError(.fileReadCorruptFile) }
        let samples = try WavReader.read(url.path).samples
        let count = Self.bursts(in: samples)
        let words = (0..<count).map { "w\(next + $0)" }
        next += count
        return words.joined(separator: " ")
    }

    static func bursts(in samples: [Int16]) -> Int {
        var count = 0
        var inWord = false
        for f in 0..<(samples.count / 160) {
            var sum: Float = 0
            for i in (f * 160)..<((f + 1) * 160) {
                let v = Float(samples[i]) / 32_768
                sum += v * v
            }
            let loud = (sum / 160).squareRoot() > 0.02
            if loud, !inWord { count += 1 }
            inWord = loud
        }
        return count
    }
}

/// Synthetic speech at 16 kHz: words are 0.35 s tones with 0.12 s gaps, phrases end in a
/// 1 s pause; a faint noise floor throughout.
private func syntheticSpeech(phrases: [Int]) -> (samples: [Int16], words: Int) {
    var samples: [Int16] = []
    var seed: UInt32 = 7
    func noise() -> Int16 {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return Int16(Int(seed >> 24) - 128) / 4
    }
    func silence(_ seconds: Double) {
        for _ in 0..<Int(seconds * 16_000) { samples.append(noise()) }
    }
    func word() {
        for i in 0..<Int(0.35 * 16_000) {
            samples.append(Int16(sin(Double(i) * 2 * .pi * 220 / 16_000) * 0.3 * 32_767))
        }
    }
    for (p, count) in phrases.enumerated() {
        for w in 0..<count {
            word()
            if w < count - 1 { silence(0.12) }
        }
        if p < phrases.count - 1 { silence(1.0) }
    }
    return (samples, phrases.reduce(0, +))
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

    // MARK: P2 Turbo

    func testPauseCutsLandInPausesAndNeverSplitAWord() {
        let speech = syntheticSpeech(phrases: [12, 12, 12, 12, 12, 12, 100])
        let chunker = TellPauseChunker()
        let cuts = chunker.cuts(over: speech.samples)
        XCTAssertGreaterThanOrEqual(cuts.count, 3, "pauses and the long run without one are cut")
        var start = 0
        for cut in cuts {
            XCTAssertGreaterThanOrEqual(Double(cut - start) / 16_000, chunker.minSegment, "no piece under 8 s")
            // The cut sample sits in silence.
            let around = speech.samples[max(0, cut - 80)..<min(speech.samples.count, cut + 80)]
            XCTAssertLessThan(around.map { abs(Int($0)) }.max() ?? 0, 600, "cut at \(cut) in silence")
            start = cut
        }
        var bursts = 0
        var previous = 0
        for cut in cuts + [speech.samples.count] {
            bursts += BurstTranscriber.bursts(in: Array(speech.samples[previous..<cut]))
            previous = cut
        }
        XCTAssertEqual(bursts, speech.words, "every word in exactly one piece")
        XCTAssertTrue(chunker.cuts(over: syntheticSpeech(phrases: [10]).samples).isEmpty, "short dictations stay one pass")
    }

    func testTurboStitchesPiecesWithoutDuplicateOrDroppedWords() async throws {
        let speech = syntheticSpeech(phrases: [12, 12, 12, 12, 12])
        let transcriber = BurstTranscriber()
        let turbo = TellPauseTurbo(source: nil) { url in try await transcriber.transcribe(url) }
        var offset = 0
        while offset < speech.samples.count {
            let end = min(speech.samples.count, offset + 16_000)
            turbo.ingest(Array(speech.samples[offset..<end]))
            offset = end
        }
        XCTAssertGreaterThan(turbo.piecesStarted, 0, "pieces went out while recording")
        let text = await turbo.finish()
        XCTAssertEqual(text, (1...speech.words).map { "w\($0)" }.joined(separator: " "))
    }

    func testTurboFallsBackToOnePassWhenAPieceFailsOrNothingWasCut() async throws {
        let speech = syntheticSpeech(phrases: [12, 12, 12])
        let failing = BurstTranscriber()
        await failing.failOn(1)
        let turbo = TellPauseTurbo(source: nil) { url in try await failing.transcribe(url) }
        turbo.ingest(speech.samples)
        let failed = await turbo.finish()
        XCTAssertNil(failed, "a failed piece means the whole recording in one pass")

        let short = TellPauseTurbo(source: nil) { _ in "x" }
        short.ingest(syntheticSpeech(phrases: [8]).samples)
        let none = await short.finish()
        XCTAssertNil(none, "nothing cut: one pass as before")
    }

    func testTheGrowingRecordingIsReadOnlyOnceAndPastAnyPaddingChunk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("d020-growing-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        // RIFF/WAVE, fmt, a FLLR padding chunk as AVAudioRecorder writes, then data with size 0.
        var head = WavWriter.data(samples: [], sampleRate: 16_000)
        let dataChunk = head.subdata(in: 36..<44)
        head = head.subdata(in: 0..<36)
        head.append(contentsOf: Array("FLLR".utf8))
        head.append(contentsOf: [8, 0, 0, 0])
        head.append(Data(count: 8))
        head.append(dataChunk)
        let first: [Int16] = [1, -2, 3, 300]
        try (head + first.withUnsafeBufferPointer { Data(buffer: $0) }).write(to: url)

        var reader = TellGrowingWAV()
        XCTAssertEqual(reader.readNew(from: url), first)
        XCTAssertEqual(reader.readNew(from: url), [], "nothing new")
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([5, 0, 6]))
        XCTAssertEqual(reader.readNew(from: url), [5], "an odd byte waits for its pair")
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        XCTAssertEqual(reader.readNew(from: url), [6])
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
